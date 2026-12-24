# 03 · 几千至上万行存量模块重构：五步先扩后缩演进规范

## 一、 五阶段不断流重构流水线（先锁、再扩、后迁、终删）
1. **阶段 0 · 表征测试与黄金快照锁定（0 行业务重构）**：先为老模块补齐表征测试（Characterization Tests）合入主干，固化包含历史怪癖在内的全部真实输入输出。
2. **阶段 1 · 植入抽象接缝或适配桥（Expand 起点）**：100–200 行小 PR 植入 Facade 或新旧签名转发层，100% 流量仍走旧实现。
3. **阶段 2 · 并行构建新核与影子双跑（Shadow 模式）**：平级 Worktree 并行编写新核并通过 `posture:stack-land mode:pipeline` 滚动合入主干；开启异步影子双跑比对直至差异归零。
4. **阶段 3 · 调用点迁移**：80% 机械替换用 `ast-grep` / `jscodeshift` 单提 `mechanical-codemod` PR；20% 复杂语义按互斥目录派多 Worktree 并行改写。
5. **阶段 4 · 切流与整包删除（Contract 收尾）**：100% 切流稳定后，提纯删除 PR 清理 `Legacy*` 旧代码与临时开关。

## 二、 重构期四条铁血纪律
1. **严禁重构与改业务/修老 Bug 同单**：外部行为必须 100% 等价；发现历史老 Bug 仅保留原行为并标 `// TODO(issue): legacy behavior preserved`。
2. **存量测试 CI 只读锁**：`refactor-pure` / `refactor` PR 严禁修改、删除或改名禁用既有测试文件（CI Gate 3 硬拦截）。
3. **移动与修改物理拆单**：`git mv` 文件搬迁必须单独提第 1 个 PR（含测试目录时由人工核准加 `allow-test-edit` 标签），合入后再提第 2 个 PR 改内部逻辑。
4. **本地封账强制核对等价性**：`local-peer-review.sh r1` 严格按 `REVIEW.md` 核查空值、异常、时序、事务与精度等价。
