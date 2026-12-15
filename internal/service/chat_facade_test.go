package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/yunhou/users/internal/inference/access"
	"github.com/yunhou/users/internal/inference/catalog"
	"github.com/yunhou/users/internal/inference/domain"
	"github.com/yunhou/users/internal/inference/gateway"
	"github.com/yunhou/users/internal/inference/providers"
	"github.com/yunhou/users/internal/model"
)

// chat_facade_test.go — 评审批次7 Minor-4/5 验收 + R7-N4a/N4b 契约对齐：
// Minor-4：CodeUnpricedCapability（运营定价配置错误）映射为 500 类而不是
// 403「无权限」；Minor-5：AllowedModels 非哨兵错误记录日志并透传。
// N4a：AllowedModels 的「无计费账户」哨兵 → ErrChatNoAccess（403 对齐
// legacy）；N4b：CodeNotFound/CodeModelNotAllowed/CodeInvalidKey 拆分
// 为未知模型 400 / 无权益 403 / 无访问 403。

// facadeKeyStore 是 access.KeyStore 的手写桩（CLAUDE.md：hand-rolled
// doubles）；只有 GetBillingAccountByUser / ListActiveEntitlements 的返回
// 对本测试有意义。
type facadeKeyStore struct {
	accountErr error
	account    *domain.BillingAccount
	ents       []domain.Entitlement
	entsErr    error
}

func (f *facadeKeyStore) EnsureBillingAccount(context.Context, string) (*domain.BillingAccount, error) {
	return nil, errors.New("not implemented")
}
func (f *facadeKeyStore) GetBillingAccountByUser(context.Context, string) (*domain.BillingAccount, error) {
	if f.account != nil {
		return f.account, nil
	}
	return nil, f.accountErr
}
func (f *facadeKeyStore) GetBillingAccountByID(context.Context, string) (*domain.BillingAccount, error) {
	return nil, errors.New("not implemented")
}
func (f *facadeKeyStore) ListActiveEntitlements(context.Context, string, time.Time) ([]domain.Entitlement, error) {
	return f.ents, f.entsErr
}
func (f *facadeKeyStore) InsertAPIKey(context.Context, *domain.APIKey, string) error {
	return errors.New("not implemented")
}
func (f *facadeKeyStore) GetAPIKeyByPrefix(context.Context, string) (*domain.APIKey, string, error) {
	return nil, "", errors.New("not implemented")
}
func (f *facadeKeyStore) GetAPIKeyByID(context.Context, string) (*domain.APIKey, error) {
	return nil, errors.New("not implemented")
}
func (f *facadeKeyStore) ListAPIKeysByAccount(context.Context, string, int, int) ([]domain.APIKey, int64, error) {
	return nil, 0, errors.New("not implemented")
}
func (f *facadeKeyStore) UpdateAPIKey(context.Context, *domain.APIKey) error {
	return errors.New("not implemented")
}
func (f *facadeKeyStore) RevokeAPIKey(context.Context, string, time.Time) (bool, error) {
	return false, errors.New("not implemented")
}
func (f *facadeKeyStore) MarkAPIKeyExpired(context.Context, string) error {
	return errors.New("not implemented")
}
func (f *facadeKeyStore) TouchAPIKeyLastUsed(context.Context, string, time.Time) error {
	return errors.New("not implemented")
}

// stubSnapshotSource 是 gateway.SnapshotSource 的手写桩（同 facadeKeyStore
// 风格）：直接喂快照或错误，驱动就绪闸门单元测试。
type stubSnapshotSource struct {
	snap *catalog.Snapshot
	err  error
}

func (s stubSnapshotSource) Current(context.Context) (*catalog.Snapshot, error) {
	return s.snap, s.err
}

// facadeRevisionSource 是 SnapshotCache 的 revisionSource 手写桩（head 探针
// + 全量加载），用于经真实 cache 驱动冷启动路径——而非手注哨兵。
type facadeRevisionSource struct {
	headErr error
	rev     *domain.ConfigRevision
	revErr  error
}

func (s *facadeRevisionSource) ActiveRevisionHead(context.Context, domain.ConfigScope) (int64, int, error) {
	return 0, 0, s.headErr
}
func (s *facadeRevisionSource) ActiveRevision(context.Context, domain.ConfigScope) (*domain.ConfigRevision, error) {
	return s.rev, s.revErr
}

// facadeCatalogStore 是 catalog.Store 的手写桩（同 facadeKeyStore 风格）：
// 只有 ActiveRevision 对 AllowedModels 的 ListPublishedModels 读路径有意义，
// 其余方法永不触达。
type facadeCatalogStore struct {
	rev *domain.ConfigRevision
	err error
}

func (s *facadeCatalogStore) ActiveRevision(context.Context, domain.ConfigScope) (*domain.ConfigRevision, error) {
	return s.rev, s.err
}
func (s *facadeCatalogStore) InsertModel(context.Context, *domain.Model) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) GetModel(context.Context, string) (*domain.Model, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ListModels(context.Context, domain.ModelFilter) ([]domain.Model, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) UpdateModel(context.Context, *domain.Model) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) DeleteModel(context.Context, string) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) InsertProvider(context.Context, *domain.Provider) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) GetProvider(context.Context, string) (*domain.Provider, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) GetProviderByCode(context.Context, string) (*domain.Provider, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ListProviders(context.Context, string, int) ([]domain.Provider, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) UpdateProvider(context.Context, *domain.Provider) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) DeleteProvider(context.Context, string) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) InsertDeployment(context.Context, *domain.Deployment) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) GetDeployment(context.Context, string) (*domain.Deployment, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) FindDeployment(context.Context, string, string, string) (*domain.Deployment, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ListDeployments(context.Context, domain.DeploymentFilter) ([]domain.Deployment, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) UpdateDeployment(context.Context, *domain.Deployment) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) DeleteDeployment(context.Context, string) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) InsertRoute(context.Context, *domain.ModelRoute) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) GetRoute(context.Context, string) (*domain.ModelRoute, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ListRoutes(context.Context, string) ([]domain.ModelRoute, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) UpdateRoute(context.Context, *domain.ModelRoute) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) DeleteRoute(context.Context, string) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) InsertConfigRevision(context.Context, *domain.ConfigRevision) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) ActivateRevision(context.Context, domain.ConfigScope, int) error {
	return errors.New("not implemented")
}
func (s *facadeCatalogStore) ActiveRevisionMeta(context.Context, domain.ConfigScope) (*domain.RevisionMeta, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ActiveRevisionHead(context.Context, domain.ConfigScope) (int64, int, error) {
	return 0, 0, errors.New("not implemented")
}
func (s *facadeCatalogStore) GetRevision(context.Context, domain.ConfigScope, int) (*domain.ConfigRevision, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) ListRevisionMetas(context.Context, domain.ConfigScope, int, int) ([]domain.RevisionMeta, error) {
	return nil, errors.New("not implemented")
}
func (s *facadeCatalogStore) LatestRevision(context.Context, domain.ConfigScope) (int, error) {
	return 0, errors.New("not implemented")
}
func (s *facadeCatalogStore) BeginPublish(context.Context) (catalog.PublishTx, error) {
	return nil, errors.New("not implemented")
}

// AllowedModels 全路径：已发布 ∩ 有权益的模型映射为视图模型——目录声明的
// input_modalities 原样透传，未声明的模型按缺省放行归一为 ["text","image"]，
// Default 仅默认模型为 true，Provider 取首个 active deployment 的 provider code。
func TestChatFacade_AllowedModels_ModalitiesPassthroughAndDefault(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		account: &domain.BillingAccount{ID: "ba-1", UserID: "u-1", Status: "active"},
		ents:    []domain.Entitlement{{ID: "e-1", ModelIDs: []string{"glm-4.6", "glm-4.6v", "glm-legacy"}}},
	}, nil)
	rev := &domain.ConfigRevision{
		ID: 1, Scope: domain.ScopeCatalog, Revision: 1, IsActive: true,
		Payload: domain.ExtensionConfig{SchemaVersion: 1, Raw: catalog.BuildCatalogPayload(
			[]domain.Model{
				{ID: "glm-4.6", DisplayName: "GLM 4.6", Lifecycle: domain.LifecycleActive,
					InputModalities: []string{"text"}, OutputModalities: []string{"text"},
					ContextTokens: 1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}},
				{ID: "glm-4.6v", DisplayName: "GLM 4.6V", Lifecycle: domain.LifecycleActive,
					InputModalities: []string{"text", "image"}, OutputModalities: []string{"text"},
					ContextTokens: 1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}},
				// 未声明 input_modalities：缺省放行，透出归一为 ["text","image"]。
				{ID: "glm-legacy", DisplayName: "GLM Legacy", Lifecycle: domain.LifecycleActive,
					OutputModalities: []string{"text"},
					ContextTokens:    1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}},
			},
			[]domain.Provider{{ID: "prov-1", Code: "zhipu", DisplayName: "Zhipu", AccessType: domain.AccessOfficialAPI, Status: "active"}},
			[]domain.Deployment{{ID: "dep-1", ProviderID: "prov-1", UpstreamModel: "glm-4.6",
				BaseURL: "https://api.example.com", Protocol: domain.ProtocolOpenAIChat,
				ConnectTimeout: 5 * time.Second, RequestTimeout: 30 * time.Second,
				Status: domain.DeploymentActive}},
			[]domain.ModelRoute{
				{ID: "r-1", ModelID: "glm-4.6", DeploymentID: "dep-1", Weight: 1, Enabled: true},
				{ID: "r-2", ModelID: "glm-4.6v", DeploymentID: "dep-1", Weight: 1, Enabled: true},
				{ID: "r-3", ModelID: "glm-legacy", DeploymentID: "dep-1", Weight: 1, Enabled: true},
			})},
	}
	cat := catalog.NewService(&facadeCatalogStore{rev: rev})
	cat.SetPriceCheck(func(context.Context, string) (bool, error) { return true, nil })
	snap, err := catalog.ParseSnapshot(rev)
	if err != nil {
		t.Fatalf("ParseSnapshot: %v", err)
	}
	f := NewChatGatewayFacade(nil, resolver, cat, stubSnapshotSource{snap: snap}, "glm-4.6")

	models, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website")
	if err != nil {
		t.Fatalf("AllowedModels: %v", err)
	}
	if len(models) != 3 {
		t.Fatalf("models = %+v, want 3（已发布 ∩ 有权益）", models)
	}
	byID := make(map[string]ChatModelInfo, len(models))
	for _, m := range models {
		byID[m.ID] = m
	}
	def, ok := byID["glm-4.6"]
	if !ok {
		t.Fatalf("glm-4.6 missing: %+v", models)
	}
	if !def.Default {
		t.Errorf("glm-4.6 Default = false, want true（默认模型）")
	}
	if len(def.InputModalities) != 1 || def.InputModalities[0] != "text" {
		t.Errorf("glm-4.6 InputModalities = %v, want [text]", def.InputModalities)
	}
	if def.Provider != "zhipu" {
		t.Errorf("glm-4.6 Provider = %q, want zhipu（active deployment 的 provider code）", def.Provider)
	}
	vis, ok := byID["glm-4.6v"]
	if !ok {
		t.Fatalf("glm-4.6v missing: %+v", models)
	}
	if vis.Default {
		t.Errorf("glm-4.6v Default = true, want false（非默认模型）")
	}
	if len(vis.InputModalities) != 2 || vis.InputModalities[0] != "text" || vis.InputModalities[1] != "image" {
		t.Errorf("glm-4.6v InputModalities = %v, want [text image]（目录声明原样透传）", vis.InputModalities)
	}
	legacy, ok := byID["glm-legacy"]
	if !ok {
		t.Fatalf("glm-legacy missing: %+v", models)
	}
	if len(legacy.InputModalities) != 2 || legacy.InputModalities[0] != "text" || legacy.InputModalities[1] != "image" {
		t.Errorf("glm-legacy InputModalities = %v, want [text image]（未声明缺省放行归一）", legacy.InputModalities)
	}
}

// AllowedModels 读路径中段的瞬时错误（权益加载 / 目录加载 / 快照源）一律
// 透传，不吞掉伪装成空列表或权限语义（对齐 Minor-5 的透传裁定）。
func TestChatFacade_AllowedModels_MidPathErrorsPropagate(t *testing.T) {
	t.Parallel()
	boom := errors.New("db connection reset")
	activeAccount := &domain.BillingAccount{ID: "ba-1", UserID: "u-1", Status: "active"}

	// AuthorizedModelIDs：权益加载失败 → 透传。
	resolver := access.NewResolver(&facadeKeyStore{account: activeAccount, entsErr: boom}, nil)
	f := NewChatGatewayFacade(nil, resolver, nil, nil, "glm-4.6")
	if _, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website"); !errors.Is(err, boom) {
		t.Fatalf("entitlements err = %v, want 透传 %v", err, boom)
	}

	// ListPublishedModels：目录加载失败 → 透传。
	resolver = access.NewResolver(&facadeKeyStore{account: activeAccount, ents: []domain.Entitlement{{SourceType: domain.SourceSubscription, ModelIDs: []string{"glm-4.6"}}}}, nil)
	cat := catalog.NewService(&facadeCatalogStore{err: boom})
	f = NewChatGatewayFacade(nil, resolver, cat, nil, "glm-4.6")
	if _, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website"); !errors.Is(err, boom) {
		t.Fatalf("catalog err = %v, want 透传 %v", err, boom)
	}

	// snapshots.Current：快照源失败 → 透传。
	snaplessCat := catalog.NewService(&facadeCatalogStore{rev: &domain.ConfigRevision{
		ID: 1, Scope: domain.ScopeCatalog, Revision: 1, IsActive: true,
		Payload: domain.ExtensionConfig{SchemaVersion: 1, Raw: catalog.BuildCatalogPayload(
			[]domain.Model{{ID: "glm-4.6", DisplayName: "GLM 4.6", Lifecycle: domain.LifecycleActive,
				InputModalities: []string{"text"}, OutputModalities: []string{"text"},
				ContextTokens: 1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}}},
			[]domain.Provider{{ID: "prov-1", Code: "zhipu", DisplayName: "Zhipu", AccessType: domain.AccessOfficialAPI, Status: "active"}},
			[]domain.Deployment{{ID: "dep-1", ProviderID: "prov-1", UpstreamModel: "glm-4.6",
				BaseURL: "https://api.example.com", Protocol: domain.ProtocolOpenAIChat,
				ConnectTimeout: 5 * time.Second, RequestTimeout: 30 * time.Second,
				Status: domain.DeploymentActive}},
			[]domain.ModelRoute{{ID: "r-1", ModelID: "glm-4.6", DeploymentID: "dep-1", Weight: 1, Enabled: true}})},
	}})
	snaplessCat.SetPriceCheck(func(context.Context, string) (bool, error) { return true, nil })
	f = NewChatGatewayFacade(nil, resolver, snaplessCat, stubSnapshotSource{err: boom}, "glm-4.6")
	if _, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website"); !errors.Is(err, boom) {
		t.Fatalf("snapshots err = %v, want 透传 %v", err, boom)
	}
}

func TestMapGatewayError_UnpricedCapabilityIsUpstreamError(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		err  error
		want error
	}{
		// Minor-4：运营定价配置错误 → 500 类（与真实权益拒绝区分开）。
		{"unpriced_capability", domain.NewError(domain.CodeUnpricedCapability, "no price"), ErrChatUpstreamError},
		// N4b 拆分（对齐 legacy）：
		// 目录查无此模型 id → ErrChatUnknownModel（400，picker 回退默认）；
		// 模型存在但无权益 → ErrChatModelNotAllowed（403 legacy checkAccess 文案）；
		// 账户停用 → ErrChatNoAccess（403）。
		{"model_not_allowed", domain.NewError(domain.CodeModelNotAllowed, "denied"), ErrChatModelNotAllowed},
		{"invalid_key", domain.NewError(domain.CodeInvalidKey, "denied"), ErrChatNoAccess},
		{"not_found", domain.NewError(domain.CodeNotFound, "no such model"), ErrChatUnknownModel},
		{"rate_limited", domain.NewError(domain.CodeRateLimited, "slow down"), ErrChatRateLimited},
		{"internal", domain.NewError(domain.CodeInternal, "boom"), ErrChatUpstreamError},
		// R7-N1：目录冷启动（无已验证快照）哨兵 → 503，不得伪装成 403/500。
		{"no_verified_snapshot", fmt.Errorf("%w: active revision unavailable: db gone", catalog.ErrNoVerifiedSnapshot), ErrChatNotReady},
		// 评审修复 C1 验证：gateway 把 Current 错误包成 CodeInternal
		// （gateway/service.go:310），domain.Error.Unwrap 暴露 cause，
		// 哨兵穿透 WrapError 后仍被 errors.Is 命中。
		{"wrapped_no_verified_snapshot", domain.WrapError(domain.CodeInternal, "gateway: catalog snapshot unavailable",
			fmt.Errorf("%w: active revision unavailable: db gone", catalog.ErrNoVerifiedSnapshot)), ErrChatNotReady},
		// R7-N4 契约差异修复：failover 包装（CodeUpstreamUnavailable +
		// DispatchError cause）按链上真实状态码分类，对齐 legacy：
		// 上游 429（候选全限流）→ 429；上游 4xx → ChatUpstreamRejection
		// （errors.Is 命中 ErrChatUpstreamRejected）；上游 5xx / 传输错误
		// 仍落 ErrChatUpstreamError（502）。
		{"upstream_429_exhausted", domain.WrapError(domain.CodeUpstreamUnavailable, "all compatible upstreams failed",
			&providers.DispatchError{StatusCode: 429, Body: `{"error":{"message":"slow down"}}`}), ErrChatRateLimited},
		{"upstream_4xx_rejected", domain.WrapError(domain.CodeUpstreamUnavailable, "upstream rejected the request",
			&providers.DispatchError{StatusCode: 400, Body: `{"error":{"message":"maximum context length exceeded","code":"context_length_exceeded"}}`}), ErrChatUpstreamRejected},
		{"upstream_500", domain.WrapError(domain.CodeUpstreamUnavailable, "all compatible upstreams failed",
			&providers.DispatchError{StatusCode: 500, Body: `{"error":{"message":"boom"}}`}), ErrChatUpstreamError},
		{"upstream_transport", domain.WrapError(domain.CodeUpstreamUnavailable, "all compatible upstreams failed",
			&providers.DispatchError{Err: errors.New("connection refused")}), ErrChatUpstreamError},
		// T7:服务端**配置**不可用（已发布目录里该模型没有可调度路由、权益
		// 策略带未实现的超额模式……）→ 明确文案，不是「上游错误」，也不
		// 承诺重试（配置不会自愈）。
		{"config_unavailable", &gateway.ErrConfigUnavailable{Err: domain.NewError(domain.CodeUpstreamUnavailable,
			"model m has no dispatchable route")}, ErrChatConfigUnavailable},
		// T8:能力不兼容（无部署能承载图片/显式推理档位）→ 明确的能力拒绝
		// 哨兵（400），**不是**「上游拒绝」（502）：请求从未出站、零预占，
		// 把责任推给上游并邀请一次注定失败的重试都是错的。
		{"capability_unsupported", &gateway.ErrCapabilityUnsupported{Err: domain.NewError(domain.CodeInvalidInput,
			"model m has no deployment that can carry image input")}, ErrChatCapabilityUnsupported},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := mapGatewayError(c.err); !errors.Is(got, c.want) {
				t.Errorf("mapGatewayError(%v) = %v, want %v", c.err, got, c.want)
			}
		})
	}
}

// R7-N4：facade 的上游 4xx 拒绝必须与 legacy classifyUpstreamRejection
// 产生逐字段相同的结构化分类（status/code/message），kaya 依赖
// data.upstream_code 区分失败类别。
func TestMapGatewayError_UpstreamRejectionMatchesLegacyClassification(t *testing.T) {
	t.Parallel()
	body := `{"error":{"message":"This model's maximum context length is 8192 tokens","code":"context_length_exceeded"}}`
	legacy := classifyUpstreamRejection(400, []byte(body))
	got := mapGatewayError(domain.WrapError(domain.CodeUpstreamUnavailable,
		"upstream rejected the request", &providers.DispatchError{StatusCode: 400, Body: body}))
	var rej *ChatUpstreamRejection
	if !errors.As(got, &rej) {
		t.Fatalf("err = %v, want *ChatUpstreamRejection", got)
	}
	if rej.Status != legacy.Status || rej.Code != legacy.Code || rej.Message != legacy.Message {
		t.Errorf("facade rejection = %+v, want legacy classification %+v", rej, legacy)
	}
}

// N4a：无计费账户 = 无有效订阅 → ErrChatNoAccess（403），对齐 legacy
// accessPlan；不再是 200 空列表（picker 对 403 隐藏选择器，200 空数组会
// 让 picker 静默消失且与服务故障无法区分）。
func TestChatFacade_AllowedModels_NoAccountIsNoAccess(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		accountErr: domain.NewError(domain.CodeNotFound, "billing account not found"),
	}, nil)
	f := NewChatGatewayFacade(nil, resolver, nil, nil, "m")
	models, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website")
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("err = %v, want ErrChatNoAccess（无计费账户 → 403，对齐 legacy）", err)
	}
	if models != nil {
		t.Errorf("models = %+v, want nil（403 下不返回列表）", models)
	}
}

func TestChatFacade_AllowedModels_TransientErrorPropagates(t *testing.T) {
	t.Parallel()
	boom := errors.New("db connection reset")
	resolver := access.NewResolver(&facadeKeyStore{accountErr: boom}, nil)
	f := NewChatGatewayFacade(nil, resolver, nil, nil, "m")
	_, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website")
	if !errors.Is(err, boom) {
		t.Fatalf("err = %v, want 透传 %v（瞬时故障不得吞掉伪装成权限语义）", err, boom)
	}
}

// --- R7-N1：facade 请求期就绪闸门（替代 boot 期 log.Fatalf） ---

// 评审修复 C1 主测试：真实冷启动形态——store 对 head 探针返回裸
// CodeNotFound（postgres mapError 对「无 active revision」的真实产出，
// 不带哨兵），经**真实 SnapshotCache.Current** 后才携带
// ErrNoVerifiedSnapshot；facade 走 cache 而非直连 store，故映射 503。
func TestChatFacade_StreamChat_RealColdStartThroughSnapshotCache(t *testing.T) {
	t.Parallel()
	src := &facadeRevisionSource{
		headErr: domain.NewError(domain.CodeNotFound, "no active catalog revision"),
	}
	cache := catalog.NewSnapshotCache(src, func(error) {})
	if _, err := cache.Current(context.Background()); !errors.Is(err, catalog.ErrNoVerifiedSnapshot) {
		t.Fatalf("cache.Current err = %v, want 携带 ErrNoVerifiedSnapshot 哨兵", err)
	}
	f := NewChatGatewayFacade(nil, nil, nil, cache, "glm-4.6")
	_, _, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady（真实冷启动形态 → 503，不得 403/500）", err)
	}
	if errors.Is(err, ErrChatNoAccess) {
		t.Fatal("冷启动失败不得伪装成 403 无权限")
	}
}

// 默认模型不在已发布快照 → ErrChatNotReady（503），且不触碰 gateway。
// gw 传 nil：闸门若未短路，ChatCompletions 会 nil deref 让测试立刻失败。
func TestChatFacade_StreamChat_DefaultModelMissingIsNotReady(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		accountErr: domain.NewError(domain.CodeNotFound, "billing account not found"),
	}, nil)
	snaps := stubSnapshotSource{snap: &catalog.Snapshot{Models: map[string]domain.Model{}}}
	f := NewChatGatewayFacade(nil, resolver, nil, snaps, "glm-4.6")
	_, _, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady（默认模型不在快照 → 503，gateway 不得被调用）", err)
	}
}

// 错误随行 route（ChatStreamer 契约）：就绪闸门失败也带回 resolved
// route，审计错误行才能按生效模型归因；客户端显式带 model 时
// LogicalModel == 客户端原值。
func TestChatFacade_StreamChat_ErrorReturnsResolvedRoute(t *testing.T) {
	t.Parallel()
	snaps := stubSnapshotSource{snap: &catalog.Snapshot{Models: map[string]domain.Model{}}}
	f := NewChatGatewayFacade(nil, nil, nil, snaps, "glm-4.6")

	_, route, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady", err)
	}
	if route == nil || route.LogicalModel != "glm-4.6" {
		t.Errorf("route = %+v, want resolved LogicalModel glm-4.6（空 model → 默认模型）", route)
	}

	_, route2, err2 := f.StreamChat(context.Background(), "u-1", "yunhou-website", "glm-x", nil, nil, nil)
	if !errors.Is(err2, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady", err2)
	}
	if route2 == nil || route2.LogicalModel != "glm-x" {
		t.Errorf("route = %+v, want LogicalModel glm-x（客户端原值）", route2)
	}
}

// 快照冷启动错误（携带 ErrNoVerifiedSnapshot 哨兵）→ ErrChatNotReady。
func TestChatFacade_StreamChat_ColdStartSentinelIsNotReady(t *testing.T) {
	t.Parallel()
	cold := fmt.Errorf("%w: active revision unavailable: db gone", catalog.ErrNoVerifiedSnapshot)
	f := NewChatGatewayFacade(nil, nil, nil, stubSnapshotSource{err: cold}, "glm-4.6")
	_, _, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady（冷启动哨兵 → 503）", err)
	}
	if errors.Is(err, ErrChatNoAccess) {
		t.Fatal("冷启动失败不得伪装成 403 无权限")
	}
}

// 就绪检查在 ResolveUserSession 之前：无计费账户的用户（旧语义 403）在
// 目录冷启动失败时也必须拿到 503 —— 验收 §7.1/7.2 与用户状态无关。
func TestChatFacade_StreamChat_ReadinessBeforeResolveUserSession(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		accountErr: domain.NewError(domain.CodeNotFound, "billing account not found"),
	}, nil)
	cold := fmt.Errorf("%w: active revision unavailable: db gone", catalog.ErrNoVerifiedSnapshot)
	f := NewChatGatewayFacade(nil, resolver, nil, stubSnapshotSource{err: cold}, "glm-4.6")
	_, _, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNotReady) {
		t.Fatalf("err = %v, want ErrChatNotReady（服务未就绪优先于用户权限分层）", err)
	}
}

// N4b：resolver CodeNotFound（无计费账户）必须在 resolver 分支显式映射为
// ErrChatNoAccess（403）——mapGatewayError 拆分后 CodeNotFound 已改指
// ErrChatUnknownModel（400 未知模型），若无显式分支，无账户用户会被误报
// 成「未知模型」。gw 传 nil：解析失败时不会触达。
func TestChatFacade_StreamChat_NoAccountResolverIsNoAccess(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		accountErr: domain.NewError(domain.CodeNotFound, "billing account not found"),
	}, nil)
	snaps := stubSnapshotSource{snap: &catalog.Snapshot{
		Models: map[string]domain.Model{"glm-4.6": {ID: "glm-4.6"}},
	}}
	f := NewChatGatewayFacade(nil, resolver, nil, snaps, "glm-4.6")
	_, route, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("err = %v, want ErrChatNoAccess（无计费账户 → 403，不得误报未知模型）", err)
	}
	if errors.Is(err, ErrChatUnknownModel) {
		t.Fatal("resolver CodeNotFound 不得落入 ErrChatUnknownModel（那是 gateway 目录查无此 id 的语义）")
	}
	// 验收场景钉：无 model 字段 + pre-stream 403 → route 随行，审计错误行
	// 记 resolved 默认模型 id（ChatStreamer 契约）。
	if route == nil || route.LogicalModel != "glm-4.6" {
		t.Errorf("route = %+v, want resolved LogicalModel glm-4.6（403 错误行按默认模型归因）", route)
	}
}

// --- 视觉门控（对齐 legacy StreamChat）：带图请求对缺省/显式声明 image
// 模态的模型放行；显式声明 ["text"]（不含 image）的模型在上游花钱之前
// 400（ErrChatModelNoVision）。 ---

// facadeImageMessages：一条带 image_url part 的用户消息（门控触发形态）。
func facadeImageMessages() []model.ChatMessage {
	return []model.ChatMessage{{
		Role:    "user",
		Content: "what is this",
		ContentParts: []model.ContentPart{
			{Type: "text", Text: "what is this"},
			{Type: "image_url", ImageURL: &model.ImageURL{URL: "https://example.com/cat.png"}},
		},
	}}
}

func TestChatFacade_StreamChat_ImageGate(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{account: &domain.BillingAccount{ID: "acct", Status: "active"}}, nil)
	snaps := stubSnapshotSource{snap: &catalog.Snapshot{Models: map[string]domain.Model{
		"glm-4.6":    {ID: "glm-4.6", InputModalities: []string{"text"}},
		"glm-4.6v":   {ID: "glm-4.6v", InputModalities: []string{"text", "image"}},
		"glm-legacy": {ID: "glm-legacy"}, // 缺省 modalities = 放行图片（default-on）
	}}}
	f := NewChatGatewayFacade(nil, resolver, nil, snaps, "glm-4.6")
	img := facadeImageMessages()

	// 显式 ["text"] 模型（默认模型路径）+ 带图 → ErrChatModelNoVision，且错误随
	// resolved route（审计按生效模型归因）。
	_, route, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", img, nil, nil)
	if !errors.Is(err, ErrChatModelNoVision) {
		t.Fatalf("err = %v, want ErrChatModelNoVision", err)
	}
	if route == nil || route.LogicalModel != "glm-4.6" {
		t.Errorf("route = %+v, want resolved LogicalModel glm-4.6", route)
	}

	// Without membership the access decision precedes the vision gate.
	f.resolver = access.NewResolver(&facadeKeyStore{accountErr: domain.NewError(domain.CodeNotFound, "billing account not found")}, nil)
	_, _, err = f.StreamChat(context.Background(), "u-1", "yunhou-website", "glm-legacy", img, nil, nil)
	if errors.Is(err, ErrChatModelNoVision) {
		t.Fatalf("err = %v, 缺省 modalities 不得被门控拦截（default-on）", err)
	}
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("err = %v, want ErrChatNoAccess（缺省放行后推进到用户解析）", err)
	}

	// vision 模型过门控 → 推进到用户解析（403 证明未被门控拦截）。
	_, _, err = f.StreamChat(context.Background(), "u-1", "yunhou-website", "glm-4.6v", img, nil, nil)
	if errors.Is(err, ErrChatModelNoVision) {
		t.Fatalf("err = %v, vision 模型不得被门控拦截", err)
	}
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("err = %v, want ErrChatNoAccess（过门控后推进到用户解析）", err)
	}

	// 无图请求不受门控影响。
	_, _, err = f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("text-only err = %v, want ErrChatNoAccess（不受门控影响）", err)
	}

	// 带图 + 未知模型 id → ErrChatUnknownModel（与无图路径的未知模型语义对齐）。
	_, _, err = f.StreamChat(context.Background(), "u-1", "yunhou-website", "ghost", img, nil, nil)
	if !errors.Is(err, ErrChatUnknownModel) {
		t.Fatalf("err = %v, want ErrChatUnknownModel（带图请求查无此模型）", err)
	}
}

// --- R7-N3：目录刷新失败继续服务旧快照（facade 层钉） ---
// SnapshotCache 层的 absorb 语义已由 snapshot_cache_edges_test.go /
// service_test.go 覆盖，这里只钉 facade 侧的可观察行为：刷新失败窗口内
// 就绪闸门照常放行（请求推进到用户解析 = 业务继续，绝不退化成 503），且
// OnRefreshError 告警被调用。

// flakyFacadeRevisionSource 手搓桩：healthy 翻 false 后 head 探针与全量
// 加载都失败——模拟「已发布后 DB 故障」的刷新失败窗口（对比
// facadeRevisionSource 的固定冷启动形态）。
type flakyFacadeRevisionSource struct {
	healthy bool
	rev     *domain.ConfigRevision
	err     error
}

func (s *flakyFacadeRevisionSource) ActiveRevisionHead(context.Context, domain.ConfigScope) (int64, int, error) {
	if !s.healthy {
		return 0, 0, s.err
	}
	return s.rev.ID, s.rev.Revision, nil
}

func (s *flakyFacadeRevisionSource) ActiveRevision(context.Context, domain.ConfigScope) (*domain.ConfigRevision, error) {
	if !s.healthy {
		return nil, s.err
	}
	return s.rev, nil
}

// facadeReadyRevision 是含默认模型 glm-4.6 的最小合法修订（就绪闸门第二段
// ——默认模型必须在快照内——也要能过）。
func facadeReadyRevision() *domain.ConfigRevision {
	return &domain.ConfigRevision{
		ID: 7, Scope: domain.ScopeCatalog, Revision: 3, IsActive: true,
		Payload: domain.ExtensionConfig{SchemaVersion: 1, Raw: json.RawMessage(
			`{"schema_version":1,` +
				`"models":[{"id":"glm-4.6","display_name":"GLM","lifecycle":"active","model_version":"",` +
				`"aliases":[],"input_modalities":["text"],"output_modalities":["text"],` +
				`"context_tokens":1000,"max_output_tokens":100,"protocols":["kaya_chat"],` +
				`"supports_tools":false,"supports_reasoning":false}],` +
				`"providers":[],"deployments":[],"routes":[]}`)},
	}
}

func TestChatFacade_RefreshFailureServesLastVerifiedSnapshot(t *testing.T) {
	t.Parallel()
	errBoom := errors.New("db gone")
	src := &flakyFacadeRevisionSource{healthy: true, rev: facadeReadyRevision(), err: errBoom}
	absorbed := 0
	cache := catalog.NewSnapshotCache(src, func(error) { absorbed++ })
	// 无计费账户的 resolver：闸门放行后的下一站是 ResolveUserSession →
	// ErrChatNoAccess（403 语义）。gw 传 nil：若闸门误判 503 之前推进到
	// gateway 会 nil deref 立刻暴露；正常路径根本不触达 gw。
	resolver := access.NewResolver(&facadeKeyStore{
		accountErr: domain.NewError(domain.CodeNotFound, "billing account not found"),
	}, nil)
	f := NewChatGatewayFacade(nil, resolver, nil, cache, "glm-4.6")

	// 首次：快照加载成功，闸门放行 → 推进到用户解析（403 语义证明过了闸门）。
	_, _, err := f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("warm err = %v, want ErrChatNoAccess（就绪闸门放行后推进到用户解析）", err)
	}
	// 刷新失败窗口：cache 兜底旧快照，闸门继续放行——可观察行为是不退化
	// 成 503（ErrChatNotReady），业务继续；告警必须触发（静默兜底会藏住
	// 卡死的目录）。
	src.healthy = false
	_, _, err = f.StreamChat(context.Background(), "u-1", "yunhou-website", "", nil, nil, nil)
	if errors.Is(err, ErrChatNotReady) {
		t.Fatal("refresh failure with a verified snapshot must NOT degrade to 503（继续服务旧快照）")
	}
	if !errors.Is(err, ErrChatNoAccess) {
		t.Fatalf("post-failure err = %v, want ErrChatNoAccess（请求照常推进到用户解析）", err)
	}
	if absorbed == 0 {
		t.Error("OnRefreshError must fire on the absorbed refresh failure")
	}
}

// T8：透出的 input_modalities = 目录声明 ∩ 派发能力（domain.AdvertisedModalities
// 是唯一定点，/chat/models 与 legacy picker 共用）。缺省放行口径不变；当已
// 发布部署不能承载图片时不再 advertise image。
func TestAdvertisedModalities(t *testing.T) {
	cases := []struct {
		name         string
		in           []string
		canServeImgs bool
		want         []string
	}{
		{"nil defaults to text+image", nil, true, []string{"text", "image"}},
		{"empty defaults to text+image", []string{}, true, []string{"text", "image"}},
		{"explicit text-only passthrough", []string{"text"}, true, []string{"text"}},
		{"passthrough", []string{"text", "image"}, true, []string{"text", "image"}},
		{"declared vision but not servable", []string{"text", "image"}, false, []string{"text"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := domain.AdvertisedModalities(tc.in, tc.canServeImgs)
			if len(got) != len(tc.want) {
				t.Fatalf("AdvertisedModalities(%v, %v) = %v, want %v", tc.in, tc.canServeImgs, got, tc.want)
			}
			for i := range got {
				if got[i] != tc.want[i] {
					t.Fatalf("AdvertisedModalities(%v, %v) = %v, want %v", tc.in, tc.canServeImgs, got, tc.want)
				}
			}
		})
	}
}

// T6：/chat 保留既有 envelope，但**本地**限制拒绝（业务速率 / 并发 /
// 额度 / 余额）必须映射成准确的业务码与说明 —— 不得降级成 generic 502
// （insufficient_balance 之前就是 502 chat upstream error），文案也不得
// 把一个从未出站的请求说成"上游限流"。
//
// 这一层是 /chat 限制语义的根因：facade 决定了 handler 看到的哨兵，
// handler 只按哨兵映射状态码与文案。
func TestMapGatewayError_LocalLimitsAreNotUpstreamErrors(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		err  error
	}{
		{"insufficient_balance", domain.NewError(domain.CodeInsufficientBalance, "wallet balance too low")},
		{"quota_exceeded", domain.NewError(domain.CodeQuotaExceeded, "plan quota exhausted")},
		{"quota_exceeded_window", domain.NewQuotaExceeded(
			[]domain.WindowBlock{{Kind: domain.WindowFiveHour}}, false)},
		{"rate_limited", domain.NewError(domain.CodeRateLimited, "account rpm exceeded")},
		{"typed_rate_limited", &domain.RateLimitError{
			Detail: domain.NewError(domain.CodeRateLimited, "account rpm exceeded"),
		}},
		{"insufficient_capacity", domain.NewError(domain.CodeInsufficientCapacity, "concurrency limit reached")},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := mapGatewayError(c.err)
			if errors.Is(got, ErrChatUpstreamError) {
				t.Errorf("a local usage limit must not be degraded to the generic upstream 502: %v", got)
			}
			if !errors.Is(got, ErrChatRateLimited) && !errors.Is(got, ErrChatConcurrencyLimited) {
				t.Errorf("mapGatewayError = %v, want a 429-class limit error", got)
			}
			if !errors.Is(got, ErrChatRequestLimited) {
				t.Errorf("mapGatewayError = %v, want the local-limit sentinel ErrChatRequestLimited", got)
			}
			if strings.Contains(got.Error(), "upstream") {
				t.Errorf("the message must not blame the upstream for a local limit: %q", got.Error())
			}
		})
	}
}

func TestMapGatewayError_RetainsKnownRateRecovery(t *testing.T) {
	for _, seconds := range []int{0, 17} {
		err := fmt.Errorf("admission: %w", &domain.RateLimitError{
			Detail:            domain.NewError(domain.CodeRateLimited, "account rpm"),
			RetryAfterSeconds: seconds,
		})
		got := mapGatewayError(err)
		var lim *ChatLimitError
		if !errors.As(got, &lim) || !errors.Is(got, ErrChatRequestLimited) {
			t.Fatalf("want local limit error, got %v", got)
		}
		if lim.Code != string(domain.CodeRateLimited) || lim.RetryAfterSeconds != seconds {
			t.Errorf("mapped limit=%+v, want rate_limited with retry=%d", lim, seconds)
		}
	}
}

// T8: facade 的 AllowedModels 投影（legacy /chat 的模型选择器）与派发能力
// 一致 —— 只有 openai_responses 部署的模型不得 advertise image（派发会在
// 准入前 400），有 openai_chat 部署的模型保留 image。
//
// 判据与 /chat/models 共用同一个能力判定（routing 的 CompatibleDeployments），
// 不能另立一条规则。
func TestChatFacade_AllowedModels_ImageModalitiesFollowDispatchCapability(t *testing.T) {
	t.Parallel()
	resolver := access.NewResolver(&facadeKeyStore{
		account: &domain.BillingAccount{ID: "ba-1", UserID: "u-1", Status: "active"},
		ents:    []domain.Entitlement{{ID: "e-1", ModelIDs: []string{"glm-v", "glm-c"}}},
	}, nil)
	rev := &domain.ConfigRevision{
		ID: 1, Scope: domain.ScopeCatalog, Revision: 1, IsActive: true,
		Payload: domain.ExtensionConfig{SchemaVersion: 1, Raw: catalog.BuildCatalogPayload(
			[]domain.Model{
				{ID: "glm-v", DisplayName: "GLM V", Lifecycle: domain.LifecycleActive,
					InputModalities: []string{"text", "image"}, OutputModalities: []string{"text"},
					ContextTokens: 1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}},
				{ID: "glm-c", DisplayName: "GLM C", Lifecycle: domain.LifecycleActive,
					InputModalities: []string{"text", "image"}, OutputModalities: []string{"text"},
					ContextTokens: 1000, MaxOutputTokens: 100, Protocols: []domain.Protocol{domain.ProtocolKayaChat}},
			},
			[]domain.Provider{{ID: "prov-1", Code: "zhipu", DisplayName: "Zhipu", AccessType: domain.AccessOfficialAPI, Status: "active"}},
			[]domain.Deployment{
				{ID: "dep-v", ProviderID: "prov-1", UpstreamModel: "glm-v",
					BaseURL: "https://api.example.com", Protocol: domain.ProtocolOpenAIResponses,
					ConnectTimeout: 5 * time.Second, RequestTimeout: 30 * time.Second,
					Status: domain.DeploymentActive},
				{ID: "dep-c", ProviderID: "prov-1", UpstreamModel: "glm-c",
					BaseURL: "https://api.example.com", Protocol: domain.ProtocolOpenAIChat,
					ConnectTimeout: 5 * time.Second, RequestTimeout: 30 * time.Second,
					Status: domain.DeploymentActive},
			},
			[]domain.ModelRoute{
				{ID: "r-v", ModelID: "glm-v", DeploymentID: "dep-v", Weight: 1, Enabled: true},
				{ID: "r-c", ModelID: "glm-c", DeploymentID: "dep-c", Weight: 1, Enabled: true},
			})},
	}
	cat := catalog.NewService(&facadeCatalogStore{rev: rev})
	cat.SetPriceCheck(func(context.Context, string) (bool, error) { return true, nil })
	snap, err := catalog.ParseSnapshot(rev)
	if err != nil {
		t.Fatalf("ParseSnapshot: %v", err)
	}
	f := NewChatGatewayFacade(nil, resolver, cat, stubSnapshotSource{snap: snap}, "glm-c")

	models, err := f.AllowedModels(context.Background(), "u-1", "yunhou-website")
	if err != nil {
		t.Fatalf("AllowedModels: %v", err)
	}
	byID := make(map[string]ChatModelInfo, len(models))
	for _, m := range models {
		byID[m.ID] = m
	}
	if got := byID["glm-v"].InputModalities; len(got) != 1 || got[0] != "text" {
		t.Errorf("glm-v InputModalities = %v, want [text] "+
			"(只有 openai_responses 部署时不得 advertise image)", got)
	}
	if got := byID["glm-c"].InputModalities; len(got) != 2 || got[0] != "text" || got[1] != "image" {
		t.Errorf("glm-c InputModalities = %v, want [text image]", got)
	}
}

func TestKayaGatewayForbiddenReasons(t *testing.T) {
	svc, subs, plans, _ := chatTestFixture(t, nil)
	plans.plans["monthly"] = &model.Plan{ID: "monthly", IsActive: true, Apps: []string{"yunhou-website"}}
	ks := &facadeKeyStore{accountErr: domain.NewError(domain.CodeNotFound, "no account")}
	snaps := stubSnapshotSource{snap: &catalog.Snapshot{Models: map[string]domain.Model{"m": {ID: "m", Lifecycle: domain.LifecycleActive}}}}
	f := NewChatGatewayFacade(nil, access.NewResolver(ks, nil), nil, snaps, "m")
	f.Membership = svc
	check := func(want string) {
		t.Helper()
		_, _, err := f.StreamChat(context.Background(), "u", "yunhou-website", "", chatMessages(), nil, nil)
		if got := ChatForbiddenReason(err); got != want {
			t.Fatalf("reason=%q want %q (err=%v)", got, want, err)
		}
	}
	check("subscription_required")
	past := time.Now().Add(-time.Hour)
	subs.subs["expired"] = &model.Subscription{UserID: "u", PlanID: "monthly", Status: "expired", ExpiresAt: &past}
	check("subscription_expired")
	seedChatActiveSub(subs, "u", "monthly")
	subs.byUserID["u"].ExpiresAt = &past
	check("subscription_expired")
	seedChatActiveSub(subs, "u", "monthly")
	check("entitlement_not_ready")
	ks.account = &domain.BillingAccount{ID: "a", Status: "active"}
	ks.ents = []domain.Entitlement{{SourceType: domain.SourcePAYG, ModelIDs: []string{"m"}}}
	check("entitlement_not_ready")
	ks.ents = []domain.Entitlement{{SourceType: domain.SourceSubscription, ModelIDs: []string{"other"}}}
	check("model_not_allowed")
	ks.ents[0].ModelIDs = []string{"m"}
	plans.plans["monthly"].ChatModels = []string{"other"}
	check("model_not_allowed")
}
