---
name: ship-stack
description: 将业务需求按 Plan 前置微审、单层/多层智能分流 TDD、本地无状态封账单调收敛（R1-R2-R3 零请示补测收口）、正式 PR 提交与云端绿灯全自动合入主干。
---

请针对用户传入的业务需求，严格按以下 5 步**全程无人值守自治推进**直至全部代码合入主干：

> **【补测试与确定性修复零请示铁律】**：在流水线推进期间，凡属**「补充/强化单测与回归断言、对齐已有开关/空值/并发门禁边界、修复编译/Lint/类型错误、拆层满足 Gate 4 行数预算」**，均属于无需人类决策的确定性工程义务——**绝对禁止暂停输出 A/B/1/2 选择题等待人类拍板，必须静默直接修完并继续推进下一栈层**！全流程仅允许在以下 3 种法定情形停机呼叫人类：① `local-peer-review.sh` 返回退出码 `42`（严禁 Agent 擅自运行 `reset` 或 `continue-sealed --human-approved` 绕过熔断）；② 修复必须破坏已合入的 `contract-spine` 公共契约、外部 API 签名或生产 DB 表结构；③ 编码方认定评审意见违背明确业务需求、写入 `rebuttal.md` 申诉后仍被驳回（或远端 CI 遭遇不可自愈的外部阻塞）。

1. **上下文加载与分层前置审查（单域 30s 微审 vs 脊柱契约 `contract-spec` 六维深审）**：
   - 先读取根 `AGENTS.md`（及其中引用的 `docs/PROJECT_CONTEXT.md`）与 `docs/solutions/` 相关经验；若当前仍在 `main`/`master` 主工作树，立即停止并按客户端提示用户切入外部 Worktree（Cursor/VS Code：`wt switch -c feat/<slug> --no-cd -x cursor -- .`；终端 CLI：`wt switch -c feat/<slug> -x agy` 或 `-x claude`；Antigravity 桌面端：先跑 `wt switch -c feat/<slug> --no-cd` 再从左侧 Projects 打开新目录对话，切勿在 `main` 会话用 `/wt-switch-create`）。
   - 使用 Superpowers 评估代码体量：若核心手写逻辑 `<= 250` 行则规划为**单层 PR**（勿把单一逻辑强拆成伪栈）；若 `> 250` 行则拆解为 **`>= 2` 层堆叠栈**（每层 150–250 行、上限 400 行且每层可独立绿灯合入主干；注意 `tests/`、`*.test.*`、`*_test.*` 免计入 Gate 4 行数预算，Rust 单测若使 `src/*.rs` 逼近 400 行可拆至 `tests/*.rs` 或 `#[cfg(test)] #[path = "<mod>_test.rs"] mod tests;`）。**分层前置门禁**：若仅属单域常规功能/修复（不改跨模块共享接口、DB 表结构或 Tauri IPC 权限），生成 `<plan.md>` 后运行 `scripts/local-peer-review.sh plan <plan.md>` 完成 30 秒微审（`< 30` 行明确小修可豁免）；**若涉及跨 Worktree 公共契约、`Wave 0` 模块架构蓝图（`docs/specs/<module>/design.md`）或共享 Schema 设计，严禁使用 `plan` 微审，必须运行 `scripts/local-peer-review.sh contract-spec <design.md>`（需修订时跑 `contract-spec-r2` / `contract-spec-r3`）挂载存量上下文完成六维深审并拿到 `SPEC_APPROVED` 印章**！
2. **红绿 TDD、提审前 4 项左移测试自检与本地封账单调收敛（`r1 / contract-r1 -> r2 -> r3`）**：
   - 加载 `source .wt-meta/env.sh`（若存在），记录起始分支名 `BASE_BRANCH="$(git rev-parse --abbrev-ref HEAD)"`。
   - **提审前 4 项左移单测硬自检**（从源头消灭漏补测试与空壳契约漏审）：① **双态覆盖**：新增/修改布尔开关、枚举或 `Option`/`null` 参数时，单测必须同时覆盖开启与关闭（非空与 `null`）正反双路径；② **并发确定性计数断言**：锁、原子忙碌槽与去重轮询必须在释放阻塞点**之前**断言精确调用计数，严禁靠 `sleep` 猜时序；③ **契约线级黄金单测（严禁纯接口/Stub 零测试裸提）**：凡定义或修改跨模块/跨进程 DTO、IPC 命令、Proto/OpenAPI Schema、契约强类型（Newtype）或 DB Migration，**必须同单编写序列化往返黄金快照单测、旧版缺省字段反序列化兼容单测及强类型不变量单测**，并显式运行 `scripts/local-peer-review.sh contract-r1`（触碰共享契约路径时普通 `r1` 亦会自动升档六维契约深审）；④ **评审修复连坐补测**：修复 `r1`/`r2` 指出的任何逻辑或契约边界项时，**必须同 commit 绑定对应的回归/契约测试**。
   - **疑难经验封账前同车沉淀（严禁 PR 合入后再跑 `/ce-compound` 另开新 PR，严禁触碰 `AGENTS.md`）**：仅当本单真正攻克了非平凡疑难根因（如并发竞态死锁、跨端协议/编码陷阱、第三方库底层缺陷或评审暴露的隐蔽架构坑）时，在当前分支（多层栈须在 `gh stack add` 派生子层前或统一挂在栈顶层，严禁回改已有子层的父分支）**提交最终本地评审前**（无论在首轮 TDD 还是 `r2`/`r3` 修复评审暴露的深层缺陷时，均须在拿到最终 `APPROVED` 之前完成）调用 `/ce-compound mode:headless` 生成 `docs/solutions/<category>/<slug>.md`，并立即执行锚定仓库根目录与 `HEAD` 的逐文件机械防污守卫：`_root="$(git rev-parse --show-toplevel)" && [[ -n "$_root" ]] && for _gf in AGENTS.md CLAUDE.md REVIEW.md CONCEPTS.md; do if git -C "$_root" cat-file -e "HEAD:${_gf}" 2>/dev/null; then git -C "$_root" checkout -f HEAD -- "${_gf}" >/dev/null 2>&1 || true; else git -C "$_root" rm -f --ignore-unmatch -- "${_gf}" >/dev/null 2>&1 || true; rm -f "${_root}/${_gf}"; fi; done`（即便当前 Shell 位于子目录、旧版插件已 `git add` 暂存或某文件尚未入库，均逐个精确还原至 `HEAD` 并彻底清理越界新建的根 `CONCEPTS.md`），确保新增沉淀严格只落在 `docs/solutions/**/*.md` 并随当前业务提交一起接受 `local-peer-review.sh` 密钥/质量封账与同单合入；常规 CRUD、样式文案与机械配置改动直接跳过。
   - **单层模式**：在当前分支完成 TDD（及可选同车 `docs/solutions/` 沉淀）与 `git commit`，运行 `scripts/local-peer-review.sh r1`；若返回码 `1`（有待修项），静默提交独立增量 commit（严禁 `--amend`）后运行 `scripts/local-peer-review.sh r2`；若 `r2` 判定账单单调收敛自动解锁 `r3`（返回码仍为 `1`），**严禁停机请示人类、严禁运行 `reset`**，直接针对残余尾项补齐修复与单测、独立 commit 后运行 `scripts/local-peer-review.sh r3` 拿 `APPROVED`（退出码 `3` 直接重试 CLI；仅退出码 `42` 立即停机汇报人类）。
   - **多层堆叠模式（`>= 2` 层）**：第 1 层运行 `gh stack init "$BASE_BRANCH"` 直接纳管当前分支，TDD 提交后按上述 `r1 -> r2 (-> r3)` 收敛闭环拿 `APPROVED`；第 2 层起运行 `gh stack add "${BASE_BRANCH}-l2"`（`l3`...），每层提交后显式指定上一层父分支运行 `scripts/local-peer-review.sh r1 <上一层分支名>`（后续增量核销跑无参 `r2` / `r3`）拿到绑定当前 `HEAD` 的 `APPROVED`。
3. **非交互提交正式 Open PR 并填报边界**：
   - **单层模式**：`git push -u origin HEAD` 并 `gh pr create` 创建正式 Open PR（严禁 `--draft`，填妥 `Declared File Bounds`——若有同车经验沉淀一并列入 `docs/solutions/`——与本地 `APPROVED` SHA；若属脊柱契约或命中 `Gate 4b` 路径则直接附带 `--label "contract-spine"`）。
   - **多层堆叠模式**：运行 `gh stack submit --auto --open` 一次性创建正式 Open PR 栈，通过 `gh stack view --json` 获取每层 PR 编号并用 `gh pr edit` 填妥 `Declared File Bounds`（涉及契约层同步加 `--add-label "contract-spine"`）。
4. **双挡位绿灯自动合入主干**：
   - 若属 `contract-spine` 公共契约（含一切命中 CI `Gate 4b` 的 `migrations/`、`schema.prisma`、`proto/`、`openapi*`、`contracts/`、Tauri `capabilities/` 及 `.contract-paths` 变更）、破坏性 DB 迁移或核心鉴权计费修改：**必须先通过 `gh pr edit --add-label "contract-spine"` 挂载契约标签**，再调用 `/ce-babysit-pr #<底PR号> posture:stack-ready mode:pipeline` 盯修至 CI 绿灯稳态后**立即停驻交人类终审拍板（单层契约 PR 亦严禁自动执行 `gh pr merge`）**。
   - 若属常规功能/修复：
     - **多层堆叠模式**：先运行 `gh stack bottom` 切回栈底分支，再调用 `/ce-babysit-pr #<栈底PR号> posture:stack-land mode:pipeline`，自动盯 CI 绿灯 → `gh stack merge --yes --squash` → `gh stack sync` 级联 Rebase 上层并重推 → 直至整栈 `MERGED` 入主干。
     - **单层模式**：调用 `/ce-babysit-pr #<PR号> mode:pipeline` 盯修至 CI `governance-and-verify` 绿灯稳态后，执行 `gh pr merge #<PR号> --squash` 合入主干（远端分支由仓库 `delete_branch_on_merge` 自动清理；外部 Worktree 内勿传 `--delete-branch` 以免触发本地切回主干冲突）。
5. **收尾清理与槽位回收（严禁合入后再写文件另开 PR）**：合入完成后（多层栈先跑 `gh stack sync --prune`），保持工作区干净，直接输出已合入 PR 摘要（及已随车归档的 `docs/solutions/` 路径，若有）与主控目录槽位回收提示（`git -C <主仓库> pull --ff-only && wt remove <起始分支>`）。
