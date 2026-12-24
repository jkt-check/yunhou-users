# 02 · 几千至上万行大型新模块：四波次推进与 `gh stack` 全自动滚动排水规范

## 一、 四波次（Wave 0–3）标准推进流
1. **Wave 0 · 架构蓝图与脊柱契约封账深审（0 行业务代码，严禁用 30s 微审替代）**：在 `docs/specs/<module>/design.md` 划分 2–3 个目录完全互斥的子域、强类型不变量、错误/幂等模型与契约测试清单，运行 **`scripts/local-peer-review.sh contract-spec docs/specs/<module>/design.md`**（自动挂载 `docs/PROJECT_CONTEXT.md` 与存量接口上下文；若有待修项则修订后跑 `contract-spec-r2` 逐条销号直至签发 `SPEC_APPROVED` 印章），再交人类架构拍板。
2. **Wave 1 · 行走骨架、契约黄金单测与可编译 Stub 先行（200–400 行入主干）**：一次性提交目录骨架、跨子域全部强类型接口、DB Migration、默认 `false` 的 Feature Flag、带 `TODO(stub)` 标记的可编译 Stub 类以及**序列化往返/缺省兼容黄金单测与 Migration 校验测试**；运行 **`scripts/local-peer-review.sh contract-r1`** 完成六维契约深审，挂 `--label "contract-spine"` 走 `posture:stack-ready` 经人类确认合入主干（`TODO(stub)` 未拔除前发版 `release-preflight.sh` 会自动阻断防半截工程外泄）。
3. **Wave 2 · 多 Worktree 子域并行 × `/ship-stack` 自动滚动排水（消化 80% 代码）**：
   - 每个外部 Worktree 负责一个独立子域，直接运行 `/ship-stack 实现 <子域名>（遵循 docs/specs/<module>/design.md）`：
     - 本地通过 `gh stack init "$(git rev-parse --abbrev-ref HEAD)"` + `gh stack add` 逐层完成 TDD（开关隔离下每层上限 300–450 行）并对上一层父分支跑通 `local-peer-review.sh r1` 封账。
     - 全栈本地 `APPROVED` 后 `gh stack submit --auto --open` 提正式 Open PR 并填妥每层 `Declared File Bounds`，执行 `gh stack bottom` 跳回栈底后自动调用 `/ce-babysit-pr #<栈底PR号> posture:stack-land mode:pipeline` 绿灯合入栈底 + `gh stack sync` 级联变基重推上层，一路滚入 `main`。
4. **Wave 3 · 拔桩联调与开闸**：单开联调 Worktree 将 `TODO(stub)` 替换为真实实现并跑通 E2E 测试，最后提独立配置微单开启 Feature Flag。

## 二、 防崩盘护栏
1. **20 行向后兼容插队契约补丁**：中途缺接口字段必须单提 `< 20 行` 向后兼容（带默认值/可选语义 + 序列化兼容单测）的 `contract-spine` 小 PR，跑通 `contract-r1` 并挂 `contract-spine` 标签经人类确认先入主干，各 Worktree 执行 `gh stack sync` 同步。
2. **每 2 层强制 `/clear` 重置编码上下文**：编码阶段每完成 2 个 Stack 层清空一次对话上下文，从 `design.md` 与 Git 状态干净接力。
