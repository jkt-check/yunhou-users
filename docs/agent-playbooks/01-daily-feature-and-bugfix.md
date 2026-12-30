# 01 · 常规并行功能开发与分级 Bug 修复 SOP

## 一、 常规多 Agent 并行 Feature（契约先行 + 本地封账 + 自动合入）
1. **Step 0 脊柱契约先行（强制六维深审 + 契约黄金单测）**：2–3 个 Worktree 并行开发同一特性的不同切面时，先独立提交 50–150 行 `contract-spine` PR（冻结共享接口/强类型不变量/DB 表结构 + 默认关闭的 Feature Flag + **序列化往返与缺省兼容黄金单测**），本地跑通 `scripts/local-peer-review.sh contract-r1` 六维契约深审，挂载 `--label "contract-spine"` 并走 `posture:stack-ready` 由人类终审确认后先合入主干（严禁把契约修改混入普通 `feat` 栈静默自动合入）。
2. **Step 1 外部建树与一句话启动**：按客户端拉起外部 Worktree（Cursor/VS Code 用 `wt switch -c feat/<issue>-<slug> --no-cd -x cursor -- .`；终端 CLI 用 `wt switch -c feat/<issue>-<slug> -x agy` 或 `-x claude`；Antigravity 桌面端先 `wt switch -c feat/<issue>-<slug> --no-cd` 再从 Projects 打开新目录），直接输入业务需求（或 `/ship-stack <需求>`），自动完成 `local-peer-review.sh plan` 微审、双态单测自检 TDD 与 `local-peer-review.sh r1/r2(/r3)` 零请示本地封账收敛。
3. **Step 2 小步实时推云端绿灯自动合入（单栈 ≤ 5 层，严禁攒巨栈）**：单层需求（`<= 250` 行）直接 `gh pr create` + `/ce-babysit-pr #<PR号> mode:pipeline` 盯绿后 `gh pr merge --squash` 立即入主干；紧耦合多层需求（`2–5` 层，推荐 `2–3` 层）每写完一小批即刻 `gh stack submit --auto --open` + `gh stack bottom` + `/ce-babysit-pr #<栈底PR> posture:stack-land mode:pipeline` 落袋后再基于新主干开下一批，随后 `wt remove` 回收工作树。落地门禁期间 P2/P3 一律记台账不推新 commit。

## 二、 Bug Fix 反转流程与三级分流（Red-Test First）
1. **四步铁律**（Superpowers `systematic-debugging`）：① 定位根因调用链 → ② 先写稳定复现红灯单测 → ③ 写最小修复变绿 → ④ 零顺手重构。
2. **三级分流**：
   - **P0 线上紧急止血（`< 30 行`）**：声明 `quick fix, skip brainstorming`，最小止血 + 1 个回归单测快审合入；若需沉淀根因，直接随止血单封账前跑 `/ce-compound mode:headless`（配受保护文件防污守卫）同车带入 `docs/solutions/`，或并入紧随其后的加固 PR，严禁在合入后为改 `AGENTS.md` 单开文档 PR。
   - **常规局部缺陷（`< 100 行`）**：免写 Plan 文档，走“红灯复现 → 最小修复 → `local-peer-review.sh r1` → 单 PR 绿灯自动合入”。
   - **跨模块架构缺陷（改共享契约或 `> 200 行`）**：升级拆分为“主干向后兼容契约补丁 PR（人工确认） + 业务修复 PR（自动合入）”。
