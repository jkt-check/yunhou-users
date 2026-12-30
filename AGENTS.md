# AGENTS.md — 仓库多 Agent 协同总纲（v3.4 分层契约深审、经验同车沉淀、零粘贴滚动合入与实机发版版）

## 1. 默认自动流水线（非主干 Worktree 收到需求即自动触发，无需人类粘贴流程提示词）
1. **指令优先级**：人类当前指令 > 战术手册（`docs/agent-playbooks/*`） > 子目录 `AGENTS.md` > `docs/PROJECT_CONTEXT.md` > 本根文件；**禁改路径与门禁红线不可逾越**。
2. **日常功能/修复分支态自动闭环（等同于内置 `/ship-stack` 技能）**：当 `HEAD` 位于常规开发分支时，自动按 4 步推进到底：
   - **① 分层前置审查与需求指北针封存（自主 `plan` 封账 vs 脊柱契约深审）**：常规单域需求先在 `<计划路径>` 固化用户需求指北针与可执行落地项，由 Agent 自主运行 `scripts/local-peer-review.sh plan <计划路径>` 交对端模型交叉评审（无需打扰人类审方案；获批后封存 `plan-state.json` 并在 `r1` 自动强制 Plan-to-Diff P1 对账，仅 `< 30 行` 小修可豁免）；**跨 Worktree 共享契约或 `docs/specs/<module>/design.md` 架构蓝图严禁跑微审，必须运行 `scripts/local-peer-review.sh contract-spec <蓝图路径>`（及 `contract-spec-r2`）挂载存量上下文完成六维深审并拿到 `SPEC_APPROVED` 印章后方可编码**。
   - **② TDD、契约黄金单测与本地封账单调收敛（补测零请示铁律）**：先 `source .wt-meta/env.sh`；提审前自检双态分支单测、并发锁释放前计数断言，**凡属 `contract-spine` / `Wave 1` 或触碰共享 Schema/Migration/IPC 路径必须附带序列化往返与缺省兼容黄金单测并跑 `contract-r1`（`r1` 检测到契约路径亦会自动升档六维深审）**；**严禁跳过 `scripts/local-peer-review.sh` 手拉自由子 Agent 评审**；单层跑 `r1`，`>= 2` 层小栈（**硬上限 ≤ 5 层，推荐 1–3 层，严禁本地攒满 10+ 层再统一提交**）先 `gh stack init "$(git rev-parse --abbrev-ref HEAD)"` 再 `gh stack add` 对父分支跑 `r1 <父分支>`。遇退出码 `1` 必须静默补修推进；仅在 `exit 42`（含同类正则/安全启发式连续 2 轮触发 `ISOMORPHIC_STOP_LOSS` 架构止损）、破坏已发布公共契约或申诉被驳回时停机交人类裁决。
   - **③ 小步实时提交正式 Open PR**：每完成 1 层（或 2–5 层紧耦合小栈）即刻提交并落袋——单层 `git push -u origin HEAD && gh pr create`；小栈 `gh stack submit --auto --open` 并填妥各层 `Declared File Bounds`（非栈底 PR 由 CI 自动跳过重型验证，无需手动切 Draft 阻塞 Babysitter）。
   - **④ 双挡位云端绿灯自动合入与 P0/P1 唯一阻断线**：高危变更（`contract-spine` / `Gate 4b` / 鉴权计费）挂 `contract-spine` 标签用 `/ce-babysit-pr #<底PR> posture:stack-ready mode:pipeline` 停绿灯交人类拍板；常规小栈用 `gh stack bottom` + `/ce-babysit-pr #<栈底PR号> posture:stack-land mode:pipeline` 逐层滚入主干后再开下一波，单层 PR 盯绿后 `gh pr merge <PR号> --squash`。**【云端 Review 覆盖铁律（对 `ce-babysit-pr` / `ce-resolve-pr-feedback` 生效）】**：PR 落地门禁期间**仅 P0/P1 缺陷允许改代码并推送**；一切 P2/P3 / nitpick / 非阻断防御性建议严禁触发代码 commit/push 与重跑 CI，统一记入 Minor 台账（`<git-common-dir>/yh-workflow/minor-ledger.md` 或仓库 `[Ledger] Minor Review Backlog` Issue）、线程回复 `Deferred to minor backlog (non-blocking P2/P3)` 并直接 resolve；同类正则/启发式安全问题严禁第 3 轮叠补丁（切换闭式机制或声明 Defense-in-Depth 边界降级 P2 台账）。
3. **封版硬化分支态自动闭环（等同于内置 `/ship-release` 技能）**：当 `HEAD` 位于 `release/v*` 分支或用户触发发版时，严格遵循 `/ship-release` 技能指令执行瞬态快照隔离、四维完备性实机「一图一测」、最多 3 轮带独立封账评审的自愈修复、自适应双路径打标回流与按分发策略协同发布（区分 Release 创建方与资产发布方）。

## 2. 项目业务上下文与已验证命令（由 Initializer 实测填入）
- **项目专属业务与架构规范（编码前必读）**：`docs/PROJECT_CONTEXT.md`（从存量 `CLAUDE.md` 无损迁移，含 OAuth 边界、订阅决策矩阵、计费/用量/模型网关与迁移顺序约束）
- 主干分支：`master`（严禁在本文件硬编码随发版变动的当前版本号，版本号唯一真相源为 Git Tag）
- 安装依赖：`go mod download`
- 本地快速确定性校验（`LOCAL_VERIFY_CMD`）：`go vet ./internal/... ./cmd/... && go build ./... && go test -run=^$ ./tests/e2e/... ./tests/integration/... && go test -race -p 1 ./internal/... ./cmd/...`
- 合入前全量测试：`go vet ./internal/... ./cmd/... && go build ./... && go test -run=^$ ./tests/e2e/... ./tests/integration/... && go test -race -p 1 ./internal/... ./cmd/...`（本机有 Postgres 并配置 `DATABASE_URL` 且已执行 `make migrate` 时，建议额外跑 `make ci-local` 与远端 `go-ci`/`go-e2e` 对齐）
- 发版全量生产构建（`RELEASE_BUILD_CMD`）：`go vet ./internal/... ./cmd/... && go test -race -p 1 ./internal/... ./cmd/... && make build`（产出 `bin/server` 与 `bin/migrate`）

## 3. Worktree 物理隔离与安全红线
- **强制外部平级 Worktree**：主仓库常驻 `master` 主干分支；一切功能开发与 `release/vX.Y.Z` 封版硬化一律在外部同级目录进行（Cursor/VS Code：`wt switch -c <branch> --no-cd -x cursor -- .`；终端 CLI：`wt switch -c <branch> -x agy` 或 `-x claude`；Antigravity 桌面端：先 `wt switch -c <branch> --no-cd` 再从 Projects 打开该目录，勿在 `master` 会话用 `/wt-switch-create`），**严禁**在主目录内新建 `.worktrees/`（存量历史目录勿动）。
- **严禁绕过门禁裸合入或裸打标**：严禁直推/强推 `master`、严禁在未通过 `release-preflight.sh` 四维实机验图前打正式 `v*` Tag、严禁对 `>= 2` 层受管栈调普通 `gh pr merge`。
- **禁改保护路径**：无人类 `allow-governance-edit` 标签时，严禁修改 `.github/**`、`.config/wt.toml`、`.worktreeinclude`、`.contract-paths`、`REVIEW.md`、`AGENTS.md`、`CLAUDE.md`、`CONCEPTS.md`、`scripts/local-peer-review.sh`、`scripts/release-preflight.sh`、`.agents/skills/ship-stack/**`、`.agents/skills/ship-release/**`、`.claude/commands/ship-stack.md` 与 `.claude/commands/ship-release.md`。
- **存量雷区地图（Landmines）**：① `internal/repo`、`internal/service`、`tests/integration`、`tests/e2e` 的 DB 测试共享同一 Postgres 并清空表，**必须 `-p 1` 串行**；`DATABASE_URL` 缺失时 `internal/*` 静默跳过 DB 测试而 `tests/{integration,e2e}` 直接失败（远端 `pr-ci.yml` 强制带 PG16 且覆盖率 `>= 80%`）；② 修改 `internal/router/**` / `internal/handler/**` / `internal/inference/**` 须与跨仓 `yunhou-deploy` 路由清单同步，受 `dashboard-route-coverage.yml` 校验；③ `migrations/001..055+` 严格按编号递增只追加不改历史，且遵循零停机先迁库后发二进制顺序；④ `internal/handler`、`internal/middleware`、`internal/util` 单测较慢（38–53s）。

## 4. PR 粒度、Minor 台账、经验沉淀库与战术手册按需路由
- **小步实时入干与栈深红线**：改动既有核心逻辑保持 **150–250 行/PR**（上限 400 行）；单条 `gh stack` **严禁超过 5 层（推荐 1–3 层，写完即刻 `stack-land` 落袋再开下一波，严禁攒成十几层巨栈再统一排水）**；特性开关隔离的新独立模块/新 Crate 可在本地逐模块评审后按架构子域合并提交（配合 `allow-large-pr`）避免数十次串行重型 CI；纯重构或 `git mv` 与业务修改物理拆单。
- **Minor 台账与定期清理**：本地 `local-peer-review.sh` 与云端 `ce-resolve-pr-feedback` 产出的 P2/P3 自动加锁去重归档至 **Git 公共目录持久台账** `<git-common-dir>/yh-workflow/minor-ledger.md`（跨 `wt remove` 回收不丢失且与 `.wt-meta` 只读指纹完全隔离，亦支持同步至 `[Ledger] Minor Review Backlog` Issue），攒批后单开 `chore/minor-cleanup` PR 统一清账。
- **问题沉淀库（编码或排障涉及相关领域前必先检索）**：`docs/solutions/`（按 `problem_type` 类别分目录存放已验证排障根因与解法，含 `module` / `tags` / `problem_type` 等 YAML frontmatter 供快速检索；新沉淀仅在本地封账前通过 `/ce-compound mode:headless` 随当前业务 PR 写入 `docs/solutions/` 并以 `git -C "$(git rev-parse --show-toplevel)"` 强制还原根治理文件与清理 `CONCEPTS.md`，严禁修改 `AGENTS.md` / `CLAUDE.md` 或新建根 `CONCEPTS.md`）。
- **场景手册**：常规并行/分级修 Bug → `docs/agent-playbooks/01-daily-feature-and-bugfix.md` | 上万行新模块四波次 → `docs/agent-playbooks/02-large-module-waves.md` | 上万行老代码重构 → `docs/agent-playbooks/03-large-refactoring.md` | 滚动排水与防雪崩 → `docs/agent-playbooks/04-pr-governance-and-rework.md` | 全自动发版与一图一测 → `docs/agent-playbooks/05-release-and-versioning.md`
