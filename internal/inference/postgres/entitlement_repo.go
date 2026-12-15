package postgres

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jmoiron/sqlx"
	"github.com/lib/pq"

	"github.com/yunhou/users/internal/inference/domain"
	"github.com/yunhou/users/internal/inference/management"
)

// entitlement_repo.go — inference_entitlements (migration 026)。
// 显式模型集合 + 来源幂等键 UNIQUE(source_type, source_id, revision)。

type entitlementRow struct {
	ID         string         `db:"id"`
	AccountID  string         `db:"billing_account_id"`
	SourceType string         `db:"source_type"`
	SourceID   string         `db:"source_id"`
	ModelIDs   pq.StringArray `db:"model_ids"`
	PolicyID   string         `db:"policy_version_id"`
	AnchorAt   time.Time      `db:"anchor_at"`
	From       time.Time      `db:"effective_from"`
	To         *time.Time     `db:"effective_to"`
	Revision   int            `db:"revision"`
	Stackable  bool           `db:"stackable"`
	Status     string         `db:"status"`
	CreatedAt  time.Time      `db:"created_at"`
	UpdatedAt  time.Time      `db:"updated_at"`
}

func (r entitlementRow) toDomain() *domain.Entitlement {
	return &domain.Entitlement{
		ID: r.ID, BillingAccountID: r.AccountID,
		SourceType: domain.EntitlementSource(r.SourceType), SourceID: r.SourceID,
		ModelIDs: []string(r.ModelIDs), PolicyVersionID: r.PolicyID,
		AnchorAt: r.AnchorAt, EffectiveFrom: r.From, EffectiveTo: r.To,
		Revision: r.Revision, Stackable: r.Stackable,
		Status:    domain.EntitlementStatus(r.Status),
		CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt,
	}
}

// PolicyRetiredError reports a grant attempt pinning a RETIRED quota
// policy version (Q1:retire = 不再允许新发放引用)。独立类型的原因:
// entitlement-sync worker 把 CodeConflict 当「并发发放者先到」的良性竞争
// 立即重排——退役拒绝若只凭 code 区分会被误归类成热循环(评审轮3
// finding 1),调用方必须 errors.As 先判类型再看 code。
type PolicyRetiredError struct {
	PolicyVersionID string
}

func (e *PolicyRetiredError) Error() string {
	return "quota policy version " + e.PolicyVersionID + " is retired (不再允许新发放引用)"
}

// Unwrap keeps the domain mapping at CodeConflict (HTTP 面仍是 409)。
func (e *PolicyRetiredError) Unwrap() error {
	return domain.NewError(domain.CodeConflict, e.Error())
}

// lockPolicyForGrantTx locks the policy row FOR KEY SHARE and rejects
// grants pinning a RETIRED version (Q1 的运营语义:retire = 不再允许新发放
// 引用)。锁与 retire 的 FOR UPDATE 互斥:grant 先拿锁则 retire 的引用
// 计数必然等到本次提交后;retire 先提交则此处读到 retired 直接拒——两个
// 方向都定序,补全评审轮2 finding 1 的 TOCTOU 残余。superseded 放行:
// 支付链路(plan_benefit_configs)可能仍指向被替代版本,拒 superseded 会
// 让已支付订单的激活静默失败;严格「读侧只认 published」需产品另行拍板
// (见 spec 2026-09-26 §3)。
func lockPolicyForGrantTx(ctx context.Context, tx *sqlx.Tx, policyVersionID string) error {
	var status string
	if err := tx.QueryRowxContext(ctx,
		`SELECT status FROM inference_policy_versions WHERE id = $1 FOR KEY SHARE`,
		policyVersionID).Scan(&status); err != nil {
		return mapError("lock policy for grant", err)
	}
	if status == "retired" {
		return &PolicyRetiredError{PolicyVersionID: policyVersionID}
	}
	return nil
}

// InsertEntitlement creates an entitlement. Duplicate grants from the same
// source+revision hit the idempotency UNIQUE key (CodeConflict).退休策略
// 版本拒绝新发放(行锁 + 同事务校验,见 lockPolicyForGrantTx)。
// 注意:本方法自持事务(BeginTxx + 锁 + 插入 + 提交)——绝不可在本 store
// 已持有 UnitOfWork 的调用栈里调用(原子性会静默拆分;MaxOpenConns(1)
// 下直接死锁)。组合事务请用 InsertEntitlementTx。
func (s *Store) InsertEntitlement(ctx context.Context, e *domain.Entitlement) error {
	tx, err := s.db.BeginTxx(ctx, nil)
	if err != nil {
		return mapError("insert entitlement begin", err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()
	if err := lockPolicyForGrantTx(ctx, tx, e.PolicyVersionID); err != nil {
		return err
	}
	status := string(e.Status)
	if status == "" {
		status = string(domain.EntitlementActive)
	}
	if e.Revision == 0 {
		e.Revision = 1
	}
	err = tx.QueryRowxContext(ctx,
		`INSERT INTO inference_entitlements
		 (billing_account_id, source_type, source_id, model_ids, policy_version_id,
		  anchor_at, effective_from, effective_to, revision, stackable, status)
		 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)
		 RETURNING id, created_at, updated_at`,
		e.BillingAccountID, string(e.SourceType), e.SourceID, strArr(e.ModelIDs),
		e.PolicyVersionID, e.AnchorAt, e.EffectiveFrom, e.EffectiveTo,
		e.Revision, e.Stackable, status).
		Scan(&e.ID, &e.CreatedAt, &e.UpdatedAt)
	if err != nil {
		return mapError("insert entitlement", err)
	}
	if err := tx.Commit(); err != nil {
		return mapError("insert entitlement commit", err)
	}
	committed = true
	return nil
}

// InsertEntitlementTx is InsertEntitlement inside the caller's UnitOfWork —
// the entitlement-sync worker commits the grant and the outbox delivery
// mark in one transaction (Task 10).退休策略版本同样拒绝新发放。
func (s *Store) InsertEntitlementTx(ctx context.Context, w domain.UnitOfWork, e *domain.Entitlement) error {
	tx, err := sqlTx(w)
	if err != nil {
		return err
	}
	if err := lockPolicyForGrantTx(ctx, tx, e.PolicyVersionID); err != nil {
		return err
	}
	status := string(e.Status)
	if status == "" {
		status = string(domain.EntitlementActive)
	}
	if e.Revision == 0 {
		e.Revision = 1
	}
	err = tx.QueryRowxContext(ctx,
		`INSERT INTO inference_entitlements
		 (billing_account_id, source_type, source_id, model_ids, policy_version_id,
		  anchor_at, effective_from, effective_to, revision, stackable, status)
		 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)
		 RETURNING id, created_at, updated_at`,
		e.BillingAccountID, string(e.SourceType), e.SourceID, strArr(e.ModelIDs),
		e.PolicyVersionID, e.AnchorAt, e.EffectiveFrom, e.EffectiveTo,
		e.Revision, e.Stackable, status).
		Scan(&e.ID, &e.CreatedAt, &e.UpdatedAt)
	return mapError("insert entitlement", err)
}

// insertEntitlementOrReadWinnerTx is the getOrCreateWalletLocked pattern for
// entitlements: INSERT ... ON CONFLICT (source_type, source_id, revision)
// DO NOTHING RETURNING *; a conflicted (concurrent) create reads the winner
// back in the SAME transaction. Unlike InsertEntitlementTx + catch
// CodeConflict, no statement ever FAILS here — a unique_violation would
// abort the whole tx (25P02) and poison every subsequent statement,
// including the read-back (评审轮2 N-1: 并发 PAYG 开启的输家确定性 500).
func (s *Store) insertEntitlementOrReadWinnerTx(ctx context.Context, tx *sqlx.Tx, e *domain.Entitlement) (*domain.Entitlement, error) {
	if e.Revision == 0 {
		e.Revision = 1
	}
	// 幂等无操作短路先于退役守卫(评审轮3 finding 3):已持有同键权益的
	// 调用方 re-ensure 不因其后策略退役而报错;退役守卫只拦真正的新发放。
	// 注:当前唯一调用方(EnsurePAYGEntitlementTx)在进入本函数前已按来源
	// 键短路,此探测是为未来调用方留的防御(评审轮4 finding 2,语义是
	// 精确 revision 行,与下方竞态读回的 latest-revision 不同)。
	{
		var row entitlementRow
		err := tx.QueryRowxContext(ctx,
			`SELECT * FROM inference_entitlements
			 WHERE source_type = $1 AND source_id = $2 AND revision = $3`,
			string(e.SourceType), e.SourceID, e.Revision).StructScan(&row)
		switch {
		case err == nil:
			return row.toDomain(), nil
		case !errors.Is(err, sql.ErrNoRows):
			return nil, mapError("read entitlement by source key", err)
		}
	}
	if err := lockPolicyForGrantTx(ctx, tx, e.PolicyVersionID); err != nil {
		return nil, err
	}
	status := string(e.Status)
	if status == "" {
		status = string(domain.EntitlementActive)
	}
	var row entitlementRow
	err := tx.QueryRowxContext(ctx,
		`INSERT INTO inference_entitlements
		 (billing_account_id, source_type, source_id, model_ids, policy_version_id,
		  anchor_at, effective_from, effective_to, revision, stackable, status)
		 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)
		 ON CONFLICT (source_type, source_id, revision) DO NOTHING
		 RETURNING *`,
		e.BillingAccountID, string(e.SourceType), e.SourceID, strArr(e.ModelIDs),
		e.PolicyVersionID, e.AnchorAt, e.EffectiveFrom, e.EffectiveTo,
		e.Revision, e.Stackable, status).StructScan(&row)
	switch {
	case err == nil:
		e.ID, e.CreatedAt, e.UpdatedAt = row.ID, row.CreatedAt, row.UpdatedAt
		e.Status = domain.EntitlementStatus(status)
		return e, nil
	case errors.Is(err, sql.ErrNoRows):
		// Lost the create race — read the winner (no failed statement, the
		// tx is clean).
		return s.getLatestEntitlementBySourceTx(ctx, tx, e.SourceType, e.SourceID)
	default:
		return nil, mapError("insert entitlement", err)
	}
}

// GetLatestEntitlementBySource returns the highest-revision entitlement row
// for one source (any status). The sync path needs the retired rows too —
// a re-purchase after refund revives the same source in place.
// sql.ErrNoRows (→ CodeNotFound) when the source never granted.
func (s *Store) GetLatestEntitlementBySource(ctx context.Context, sourceType domain.EntitlementSource, sourceID string) (*domain.Entitlement, error) {
	var row entitlementRow
	err := s.db.GetContext(ctx, &row,
		`SELECT * FROM inference_entitlements
		 WHERE source_type = $1 AND source_id = $2
		 ORDER BY revision DESC, created_at DESC
		 LIMIT 1`, string(sourceType), sourceID)
	if err != nil {
		return nil, mapError("get entitlement by source", err)
	}
	return row.toDomain(), nil
}

// GetLatestEntitlementBySourceTx reads the current entitlement on the
// transaction that will converge it.
func (s *Store) GetLatestEntitlementBySourceTx(ctx context.Context, w domain.UnitOfWork, sourceType domain.EntitlementSource, sourceID string) (*domain.Entitlement, error) {
	tx, err := sqlTx(w)
	if err != nil {
		return nil, err
	}
	return s.getLatestEntitlementBySourceTx(ctx, tx, sourceType, sourceID)
}

// getLatestEntitlementBySourceTx is GetLatestEntitlementBySource on the
// caller's transaction (评审轮1 M3：持 tx 期间不得用 s.db 第二连接读——池
// 饱和时第二连接等不到可用连接即死锁).
func (s *Store) getLatestEntitlementBySourceTx(ctx context.Context, tx *sqlx.Tx, sourceType domain.EntitlementSource, sourceID string) (*domain.Entitlement, error) {
	var row entitlementRow
	err := tx.GetContext(ctx, &row,
		`SELECT * FROM inference_entitlements
		 WHERE source_type = $1 AND source_id = $2
		 ORDER BY revision DESC, created_at DESC
		 LIMIT 1`, string(sourceType), sourceID)
	if err != nil {
		return nil, mapError("get entitlement by source", err)
	}
	return row.toDomain(), nil
}

// ReviseEntitlementTx is ReviseEntitlement inside the caller's UnitOfWork.
// 退役守卫的刻意豁免(评审轮4 finding 1,与 superseded 放行同理):续费/
// 升级/复购修订的是既有消费主体,阻断 retired 目标会打断已支付客户的
// 服务连续性;Q1 的「不再允许新发放引用」字面只约束全新发放(三条
// INSERT 路径已锁)。如产品要求升级也不得切换到退役版本,另行拍板。
func (s *Store) ReviseEntitlementTx(ctx context.Context, w domain.UnitOfWork, id string, patch domain.EntitlementPatch) (*domain.Entitlement, error) {
	tx, err := sqlTx(w)
	if err != nil {
		return nil, err
	}
	var row entitlementRow
	err = tx.GetContext(ctx, &row,
		`UPDATE inference_entitlements
		 SET revision = revision + 1, updated_at = now(),
		     policy_version_id = COALESCE($2, policy_version_id),
		     model_ids = COALESCE($3::text[], model_ids),
		     effective_to = CASE WHEN $6 THEN NULL ELSE COALESCE($4, effective_to) END
		 WHERE id = $1 AND revision = $5 AND status = 'active'
		 RETURNING *`,
		id, patch.PolicyVersionID, patchStrArr(patch.ModelIDs), patch.EffectiveTo,
		patch.ExpectedRevision, patch.ClearEffectiveTo)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, domain.NewError(domain.CodeConflict,
				"revise entitlement: stale revision or entitlement not active")
		}
		return nil, mapError("revise entitlement", err)
	}
	return row.toDomain(), nil
}

// ReviveEntitlementTx returns a retired (revoked/expired) entitlement to
// active while applying the patch — the re-purchase-after-refund path.
// Same optimistic guard as ReviseEntitlement; the anchor and the
// consumption subject (ID) never change, so quota history stays attached.
// 退役守卫豁免同 ReviseEntitlementTx(消费主体连续性,见该函数注释)。
func (s *Store) ReviveEntitlementTx(ctx context.Context, w domain.UnitOfWork, id string, patch domain.EntitlementPatch) (*domain.Entitlement, error) {
	tx, err := sqlTx(w)
	if err != nil {
		return nil, err
	}
	var row entitlementRow
	err = tx.GetContext(ctx, &row,
		`UPDATE inference_entitlements
		 SET revision = revision + 1, updated_at = now(), status = 'active',
		     policy_version_id = COALESCE($2, policy_version_id),
		     model_ids = COALESCE($3::text[], model_ids),
		     effective_to = CASE WHEN $6 THEN NULL ELSE COALESCE($4, effective_to) END
		 WHERE id = $1 AND revision = $5 AND status IN ('revoked', 'expired')
		 RETURNING *`,
		id, patch.PolicyVersionID, patchStrArr(patch.ModelIDs), patch.EffectiveTo,
		patch.ExpectedRevision, patch.ClearEffectiveTo)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, domain.NewError(domain.CodeConflict,
				"revive entitlement: stale revision or entitlement not retired")
		}
		return nil, mapError("revive entitlement", err)
	}
	return row.toDomain(), nil
}

// RetireEntitlementTx flips an active entitlement to a terminal status
// (revoked on cancel/refund/lost payment evidence, expired on natural
// lapse) with the optimistic revision guard. 已消费账本与窗口不动 —— 状态
// 翻转只切断后续调用的授权来源（SelectEntitlement 只认 active）。
func (s *Store) RetireEntitlementTx(ctx context.Context, w domain.UnitOfWork, id string, expectedRevision int, to domain.EntitlementStatus) error {
	switch to {
	case domain.EntitlementRevoked, domain.EntitlementExpired, domain.EntitlementSuperseded:
	default:
		return domain.NewError(domain.CodeInvalidInput, "retire entitlement: invalid target status "+string(to))
	}
	tx, err := sqlTx(w)
	if err != nil {
		return err
	}
	res, err := tx.ExecContext(ctx,
		`UPDATE inference_entitlements
		 SET status = $2, revision = revision + 1, updated_at = now()
		 WHERE id = $1 AND revision = $3 AND status = 'active'`,
		id, string(to), expectedRevision)
	if err != nil {
		return mapError("retire entitlement", err)
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return domain.NewError(domain.CodeConflict,
			"retire entitlement: stale revision or entitlement not active")
	}
	return nil
}

// MarkExpiredEntitlements flips active entitlements whose effective_to has
// passed to status='expired' (natural lapse hygiene — authorization is
// already cut off by the effective_to bound in ListActiveEntitlements /
// SelectEntitlement; this makes the stored status honest). Idempotent.
func (s *Store) MarkExpiredEntitlements(ctx context.Context, now time.Time) (int64, error) {
	res, err := s.db.ExecContext(ctx,
		`UPDATE inference_entitlements
		 SET status = 'expired', revision = revision + 1, updated_at = now()
		 WHERE status = 'active' AND effective_to IS NOT NULL AND effective_to <= $1`,
		now.UTC())
	if err != nil {
		return 0, mapError("mark expired entitlements", err)
	}
	n, _ := res.RowsAffected()
	return n, nil
}

// ReviseEntitlement applies an in-place revision computed by the pure rules
// (access.Upgrade / access.Renew). The entitlement ID — the consumption
// subject the quota windows key on — and the original anchor NEVER change,
// so accumulated used/reserved carry over (设计 §4.2/§6: 更新限额不清空
// used/reserved；续费不提前重置窗口). Optimistic on ExpectedRevision: a
// stale writer (or a non-active entitlement) conflicts.
func (s *Store) ReviseEntitlement(ctx context.Context, id string, patch domain.EntitlementPatch) (*domain.Entitlement, error) {
	var row entitlementRow
	err := s.db.GetContext(ctx, &row,
		`UPDATE inference_entitlements
		 SET revision = revision + 1, updated_at = now(),
		     policy_version_id = COALESCE($2, policy_version_id),
		     model_ids = COALESCE($3::text[], model_ids),
		     effective_to = CASE WHEN $6 THEN NULL ELSE COALESCE($4, effective_to) END
		 WHERE id = $1 AND revision = $5 AND status = 'active'
		 RETURNING *`,
		id, patch.PolicyVersionID, patchStrArr(patch.ModelIDs), patch.EffectiveTo,
		patch.ExpectedRevision, patch.ClearEffectiveTo)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			var exists bool
			if qerr := s.db.GetContext(ctx, &exists,
				`SELECT EXISTS(SELECT 1 FROM inference_entitlements WHERE id = $1)`, id); qerr == nil && exists {
				return nil, domain.NewError(domain.CodeConflict,
					"revise entitlement: stale revision or entitlement not active")
			}
		}
		return nil, mapError("revise entitlement", err)
	}
	return row.toDomain(), nil
}

// patchStrArr encodes a patch model set: nil means "keep the current set"
// (SQL NULL → COALESCE keeps), a non-nil slice replaces it — including the
// empty slice, which grants NO models (never NULL-means-all).
func patchStrArr(s []string) interface{} {
	if s == nil {
		return nil
	}
	return pq.Array(s)
}

// GetEntitlement loads one entitlement by id.
func (s *Store) GetEntitlement(ctx context.Context, id string) (*domain.Entitlement, error) {
	var row entitlementRow
	err := s.db.GetContext(ctx, &row,
		`SELECT * FROM inference_entitlements WHERE id = $1`, id)
	if err != nil {
		return nil, mapError("get entitlement", err)
	}
	return row.toDomain(), nil
}

// ListActiveEntitlements returns the account's active entitlements at `at`
// — explicit purchases first, gifted afterwards, matching 设计 §4.2
// 显式套餐优先.
func (s *Store) ListActiveEntitlements(ctx context.Context, billingAccountID string, at time.Time) ([]domain.Entitlement, error) {
	var rows []entitlementRow
	err := s.db.SelectContext(ctx, &rows,
		`SELECT * FROM inference_entitlements
		 WHERE billing_account_id = $1 AND status = 'active'
		   AND effective_from <= $2 AND (effective_to IS NULL OR effective_to > $2)
		 ORDER BY (source_type = 'subscription') DESC, created_at ASC`,
		billingAccountID, at)
	if err != nil {
		return nil, mapError("list entitlements", err)
	}
	out := make([]domain.Entitlement, 0, len(rows))
	for _, r := range rows {
		out = append(out, *r.toDomain())
	}
	return out, nil
}

// ---------------------------------------------------------------------------
// 权益 admin 面（entitlement-model-amendment 需求 R1–R3）
// ---------------------------------------------------------------------------

// GetEntitlementTx is GetEntitlement on the caller's UnitOfWork（持 tx 期间
// 不得用 s.db 第二连接读——池饱和时第二连接等不到可用连接即死锁，先例
// getLatestEntitlementBySourceTx）。修订链路在同一事务内「读→算→写→审计」，
// 乐观锁的 revision 必须来自本事务内的读。
func (s *Store) GetEntitlementTx(ctx context.Context, w domain.UnitOfWork, id string) (*domain.Entitlement, error) {
	tx, err := sqlTx(w)
	if err != nil {
		return nil, err
	}
	var row entitlementRow
	err = tx.GetContext(ctx, &row,
		`SELECT * FROM inference_entitlements WHERE id = $1`, id)
	if err != nil {
		return nil, mapError("get entitlement", err)
	}
	return row.toDomain(), nil
}

// ListEntitlementsAdmin is the operator read surface (R3): optional filters
// on billing account / status, newest first, LIMIT/OFFSET paging. 不过滤任何
// 状态——operator 核对增补结果需要看到 revoked/expired 行（AC6 的核对面）。
// （与 customer 读面的 ListEntitlements(billingAccountID) 区分：那个是客户
// 视图专用。）
func (s *Store) ListEntitlementsAdmin(ctx context.Context, f management.EntitlementListFilter) ([]domain.Entitlement, error) {
	q := `SELECT * FROM inference_entitlements`
	var conds []string
	var args []interface{}
	if f.BillingAccountID != "" {
		args = append(args, f.BillingAccountID)
		conds = append(conds, fmt.Sprintf("billing_account_id = $%d", len(args)))
	}
	if f.Status != "" {
		args = append(args, f.Status)
		conds = append(conds, fmt.Sprintf("status = $%d", len(args)))
	}
	if len(conds) > 0 {
		q += " WHERE " + strings.Join(conds, " AND ")
	}
	q += " ORDER BY created_at DESC, id"
	if f.Limit > 0 {
		args = append(args, f.Limit)
		q += fmt.Sprintf(" LIMIT $%d", len(args))
	}
	if f.Offset > 0 {
		args = append(args, f.Offset)
		q += fmt.Sprintf(" OFFSET $%d", len(args))
	}
	var rows []entitlementRow
	if err := s.db.SelectContext(ctx, &rows, q, args...); err != nil {
		return nil, mapError("list entitlements", err)
	}
	out := make([]domain.Entitlement, 0, len(rows))
	for _, r := range rows {
		out = append(out, *r.toDomain())
	}
	return out, nil
}

// ListEntitlementsForAmend resolves an R2 batch selector to the candidate
// rows. all_active 只回 active（选择器语义即「全部活跃权益」）；
// source_plan 回该套餐来源订阅的**全部状态**行——非 active 行不被修改，
// 由服务层计入 skipped 明细（AC6：命中的 revoked/expired 行要在预演/报告
// 中可见）。ORDER BY id 保证批处理与抽样的确定性。
func (s *Store) ListEntitlementsForAmend(ctx context.Context, selectorKey, selectorVal string) ([]domain.Entitlement, error) {
	var q string
	var args []interface{}
	switch selectorKey {
	case management.SelectorAllActive:
		q = `SELECT * FROM inference_entitlements WHERE status = 'active' ORDER BY id`
	case management.SelectorSourcePlan:
		q = `SELECT * FROM inference_entitlements
		     WHERE source_type = 'subscription'
		       AND source_id IN (SELECT id::text FROM subscriptions WHERE plan_id = $1)
		     ORDER BY id`
		args = append(args, selectorVal)
	default:
		return nil, domain.NewError(domain.CodeInvalidInput, "unknown amend selector: "+selectorKey)
	}
	var rows []entitlementRow
	if err := s.db.SelectContext(ctx, &rows, q, args...); err != nil {
		return nil, mapError("list entitlements for amend", err)
	}
	out := make([]domain.Entitlement, 0, len(rows))
	for _, r := range rows {
		out = append(out, *r.toDomain())
	}
	return out, nil
}

// EnsureKayaTrial materializes only an active, time-limited trial. Use the
// published trial mapping and the same source key as the subscription
// backfill. A retired/revoked grant must never be revived on token refresh.
func (s *Store) EnsureKayaTrial(ctx context.Context, userID string) error {
	tx, err := s.db.BeginTxx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var e domain.Entitlement
	var models pq.StringArray
	err = tx.QueryRowxContext(ctx, `
        SELECT s.id, s.started_at, s.expires_at, b.policy_version_id, b.model_ids
        FROM subscriptions s JOIN plan_benefit_configs b ON b.plan_id=s.plan_id
        WHERE s.user_id=$1 AND s.plan_id='trial' AND s.product_code='kaya-membership'
        AND s.status='active' AND s.expires_at>now() AND b.grant_mode='subscription'
        FOR SHARE OF s,b`, userID).Scan(&e.SourceID, &e.EffectiveFrom, &e.EffectiveTo, &e.PolicyVersionID, &models)
	if err != nil {
		return fmt.Errorf("read trial mapping: %w", err)
	}
	if len(models) == 0 {
		return errors.New("empty trial model mapping")
	}
	_, err = s.getLatestEntitlementBySourceTx(ctx, tx, domain.SourceSubscription, e.SourceID)
	if err == nil {
		return nil
	}
	if domain.CodeOf(err) != domain.CodeNotFound {
		return err
	}
	account, err := ensureBillingAccount(ctx, tx, userID)
	if err != nil {
		return err
	}
	e.BillingAccountID = account.ID
	e.SourceType = domain.SourceSubscription
	e.ModelIDs = models
	e.Revision = 1
	e.AnchorAt = e.EffectiveFrom
	if _, err = s.insertEntitlementOrReadWinnerTx(ctx, tx, &e); err != nil {
		return err
	}
	return tx.Commit()
}
