# 04 · 左移封账单调收敛、`posture:stack-land` 自动级联合入与防雪崩熔断 SOP

## 一、 四道自动化防线与状态机流转
1. **Gate 0 · 分层前置审查（单域 30s 微审 vs 跨模块 `contract-spec` 六维封账深审）**：常规单域任务跑 `scripts/local-peer-review.sh plan <plan.md>`；跨 Worktree 架构蓝图（`docs/specs/<module>/design.md`）强制跑 `scripts/local-peer-review.sh contract-spec <design.md>`（及 `contract-spec-r2`）挂载仓库上下文拿 `SPEC_APPROVED` 印章，未拿章前代码 `r1` 硬拒收。
2. **Gate 1 · 本地无状态封账单调收敛（常规 5 条 vs 脊柱契约六维深审 8 条）**：常规层跑 `local-peer-review.sh r1 <父分支>`，脊柱契约层跑 `contract-r1`（或触碰契约/Schema/IPC 路径自动升档，强制校验序列化黄金单测）；需修补则独立 commit（同提交绑定回归单测）后跑 `r2` 仅审增量补丁；若账单单调收敛剩局部边界或单测尾项，自动静默进入封账态 `r3` 免重置收口（补单测与确定性修复全程零请示；CLI 限流退出码 `3` 免扣轮次）；仅在发散死锁、纯申诉驳回、契约冲突或 `r3` 满轮未过时返回退出码 `42` 交人类 30 秒拍板（人工放行续修用 `continue-sealed --human-approved`，严禁 Agent 擅自调用或 `reset`）。
3. **Gate 2 · 云端 `Gate 4b` 契约防夹带与双挡位自动排水**：触碰共享契约/Schema/IPC 路径的 PR 由 CI `Gate 4b` 强校验 `contract-spine` 标签并走 `posture:stack-ready` 停绿灯等人类拍板；常规业务变更自动排水：
   - **`>= 2` 层受管栈**：`gh stack submit --auto --open` 创建正式 Open PR 栈，补充各层 `Declared File Bounds`，执行 `gh stack bottom` 回到栈底分支后启动 `/ce-babysit-pr #<栈底PR_1> posture:stack-land mode:pipeline`——绿灯即自动执行 `gh stack merge #<PR_1> --yes --squash` + `gh stack sync --prune` 级联 Rebase 上层并重推，循环直至全栈落入 `main`。
   - **单层独立 PR**：`/ce-babysit-pr #<PR> mode:pipeline` 盯修至 CI 绿灯稳态后执行 `gh pr merge #<PR> --squash`。
4. **Gate 3 · 防雪崩急停保险丝**：若触发 CI 门禁红灯无法自愈或 `gh stack sync` 撞上并行冲突，服务端 Ruleset 物理拒止合入并挂起 `escalate:human` 标签，绝不污染 `main`。整栈合入后运行 `gh stack sync --prune`，并在主仓库 `git pull --ff-only` 与 `wt remove <起始分支>` 回收槽位。
