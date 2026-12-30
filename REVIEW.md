# REVIEW.md — 独立无状态对抗代码评审宪章（分层契约深审、封账滚动合入与实机发版版 v3.4）

所有代码评审与发版多模态验图必须由**独立无状态只读评审子进程**（默认 `PEER_REVIEW_MODE=self` 同端全新无状态子进程零偏见盲审，或 `PEER_REVIEW_MODE=cross` 跨模型家族异构交叉评审 `Generator != Reviewer / Judge`；严禁 `off` 关闭评审）在只读权限下执行。忽略锁文件与自动生成物，严格遵守以下收敛铁律：

## 一、 P0–P3 严重度分级、Minor 台账与封账单调收敛协议（严禁多轮拉锯与移动球门）
1. **P0 / P1 唯一阻断线（严禁为 P2 / P3 / nitpick 改代码或重跑 CI）**：
   - **P0（Critical · 必拦）**：可复现崩溃/空指针/越界/数据丢失损坏、可利用鉴权绕过/注入/密钥泄露、越界修改禁改路径、**堆叠栈单层先独立合入主干会导致主干编译失败或功能损坏**。
   - **P1（Important · 必拦）**：正常路径核心状态机或业务逻辑错误、并发竞态/死锁/事务漏回滚、重构破坏外部可观测行为等价、违反脊柱契约红线、**静默删减/缩水或将已批复计划（需求指北针 `plan-state.json`）中承诺的可执行代码/脚本/CI 交付项降级为纯文档建议**、或核心逻辑变更缺失自动化测试（含删改弱化既有断言、布尔/可空开关缺失反向分支测试）。
   - **P2 / P3（Minor / Nit · 严禁阻断，统一记台账攒批清理）**：变量/函数命名偏好、拆小函数或目录审美、注释风格、假想的未来扩展性需求、已被类型系统/错误出口/调用方兜底的防御性冗余、非热路径微优化、已被 Linter 覆盖的格式问题，以及显式标注为 `defense-in-depth` 非授权边界的边角料一律**禁止**作为阻断理由（判定仍须为 `APPROVED`）。本地评审统一输出至 `=== NON_BLOCKING_MINORS (P2/P3) ===` 由 `local-peer-review.sh` 自动加锁去重归档到 **Git 公共目录未跟踪持久台账 `<git-common-dir>/yh-workflow/minor-ledger.md`**（跨 Worktree 回收不丢失、与 `.wt-meta` 只读指纹完全隔离，不污染 Git Diff 与 `Declared File Bounds`）；云端 PR Review（`ce-babysit-pr` / `ce-resolve-pr-feedback`）遵循本宪章覆盖规则：**对 P2/P3 与 nitpick 一律记入台账（`<git-common-dir>/yh-workflow/minor-ledger.md` 或仓库滚动 GitHub Issue `[Ledger] Minor Review Backlog`）、回复 `Deferred to minor backlog (non-blocking P2/P3)` 并直接 resolve，严禁为此提交 commit/push 触发重跑 CI**，攒满 15–20 条后单开 1 个 `chore/minor-cleanup` PR 集中清理。
2. **安全 / 正则 / 启发式规则 2 轮同构架构止损与非安全边界防泛化门槛（Anti-Whack-a-Mole）**：
   - **禁止用 ad-hoc 正则或行扫描解析可执行语言（Bash/SQL/HTML/JS/Shell 路径）来充当授权边界**；
   - **非安全边界防泛化 P1 门槛**：对于**非安全授权边界的便利工具、脚手架、热升级器或配置辅助脚本**，只要正常主流输入工作完备且对异常/未支持输入具备无损保留或 fail-closed 安全兜底，极罕见人工合成语法边角料（如显式 YAML 复杂键 `? key`、跨步锚点复用、非常规嵌套组合等真实工程极少出现的构造）**严禁标为 P0/P1 阻断或要求泛化重写**，一律降级归入 `NON_BLOCKING_MINORS (P2/P3)` 台账；
   - 同一函数/模块连续 **2 轮**出现同构绕过或正则边角料时，`R2` 必须输出 `ESCALATION_REASON: ISOMORPHIC_STOP_LOSS` 触发 `exit 42` 立即终止打地鼠修补，只允许二选一：① 改用闭式机制（白名单枚举 / AST 或真实解析器 / 模板 SHA-256 校验 / OS 沙箱权限隔离 / 显式人工确认）；② 若真实安全边界已由上游权限/预览确认/可逆操作兜底，在代码注释与文档显式声明 `defense-in-depth`（非授权边界），后续同构边角料强制降级为 P2/P3 记台账。
   - 所有 P0/P1 安全修复必须在本地定向单测 + 增量复审收敛后再单次 push，严禁在远端 PR 上修一行推一次反复重跑完整 CI。
3. **第 1 轮一次性封账（`R1` Sealed Ledger：常规代码上限 5 条，脊柱契约深审上限 8 条）**：
   - 初审必须针对本层相对于父分支的净增量（`parent..HEAD`）一次性列出不超过 5 条 `[B1]..[B5]` P0/P1 阻断项（**脊柱契约深审模式上限为 8 条**：蓝图态 `[C1]..[C8]`、代码态 `[B1]..[B8]`），写明精确文件位置、触发故障机制与最小修复及单测标准，并在 `VERDICT` 前一行输出 `BLOCKER_COUNT: <N>`。
4. **第 2 轮增量核销与单调收敛判别（`R2` Delta Verification & Monotonic Gate）**：
   - 次轮复审**仅允许检视 `PRE_FIX_SHA..HEAD` 的修复增量补丁与第 1 轮封账账单**：逐项标明 `- [Bi]: RESOLVED` 或 `- [Bi]: UNRESOLVED`，并在 `VERDICT` 前输出 `UNRESOLVED_COUNT`、`NEW_REGRESSIONS` 与 `ESCALATION_REASON`（`NONE`、`ARCH_CONTRACT_CONFLICT` 或 `ISOMORPHIC_STOP_LOSS`）。
   - **严禁在第 2 轮对第 1 轮未报错的未改动代码追加新挑刺！** 若账单呈单调收敛（残余数下降，或单一条目已提交实质代码仅剩局部边界/测试收口且零新增回归）且 `ESCALATION_REASON == NONE`，自动解锁 `R3` 静默收口；若发散、纯申诉驳回、触及公共契约冲突或触发 `ISOMORPHIC_STOP_LOSS`，立即触发退出码 `42` 熔断交人类裁决。
5. **第 3 轮封账尾项终审收口与人类裁决透传（`R3` Final Sealed Tail Verification）**：
   - **所有在 `R2` 中已判定 `RESOLVED` 的条目永久销号免追诉，严禁翻案重审！** `R3` 仅核查 `R2` 残留的尾项及收口补丁本身是否闭环，严禁在终审阶段新发明超出真实工程常见输入范围的合成边角料来阻断收口；若 `R3` 仍未通过，立即触发退出码 `42` 硬熔断转交人类 30 秒拍板（人类指示继续修补或收窄/降级范围时使用 `continue-sealed --human-approved --decision "<人类裁决>"`，脚本会将该权威裁决持久写入 `human-decisions.md` 并注入后续无状态评审 Prompt，强制评审员服从人类边界且无需无意义空提交即可重审）。

## 二、 专项必查红线
1. **范围与混装检查**：严禁越出 `Declared File Bounds` 修改无关业务模块（随当前单同车新增/更新的常规 `docs/solutions/**/*.md` 疑难经验沉淀属合法伴生文档，仅核查其未泄露真实凭据且与代码修复一致，不得判为越界混装；但严禁常规业务 PR 修改根 `AGENTS.md` / `CLAUDE.md` / `REVIEW.md` 或新建根 `CONCEPTS.md`）；严禁在业务功能层混入大面积格式化或目录搬迁。
2. **Bug Fix（含封版自愈修复）先红后绿校验**：必须包含能稳定复现原缺陷的回归测试（若撤销本次业务修复代码，该测试必须必定失败），且修复上游根因而非下游吞异常。
3. **Refactor 100% 行为等价差分审计**：重构单必须逐项保持空值/默认值、异常类型/错误码、调用与事件时序、事务边界及数值精度 100% 外部等价（发现历史老 Bug 仅允许保留原行为并加 `TODO` 注释，严禁同单顺手修 Bug）；阶段 0 锁定的表征测试文件必须零修改、零删除、零改名禁用；`git mv` 必须与逻辑修改拆为独立 PR。
4. **测试驱动插件生产零污染红线**：桌面端/服务端实机自动化测试钩子（如 `tauri-plugin-wdio-webdriver`、`TAURI_WEBDRIVER_PORT` 或 Mock Auth）必须严格置于 `optional = true` 与非默认 Feature（如 `#[cfg(feature = "isolated-test")]`）条件编译隔离之下，严禁混入 `default` features 或正式发布包。
5. **`contract-spine` 与 `Wave 0 / Wave 1` 脊柱契约六维深审红线（严禁空壳接口免测放水）**：
   凡评审跨模块契约蓝图（`contract-spec`）或共享契约/Schema/Migration/IPC 代码 PR（`contract-r1` 或命中契约路径自动升档），**严禁因“仅含接口定义 / `TODO(stub)` 无运行时崩溃”而轻率放行**，必须逐项严审以下 6 条地基红线（任一缺失均按 P0/P1 打回）：
   - **① 多 Worktree 物理正交与防合并冲突接缝**：各并行子域实现文件与注册机制必须物理隔离，严禁让多个子域同时高频修改同一个中心巨型 `enum`、`match` 分发器或中心路由表而未预留模块化分片接缝；
   - **② 业务不变量与双态开关强类型收口（Parse, Don't Validate）**：前缀剥离、ID 格式规范化、单位/时区/精度、三态空值（未传 / `null` / 空串）及状态机跃迁必须在契约层收口为唯一强类型（Newtype）或单一受控解析入口，严禁把“裸原始类型 + 布尔配置开关”裸露给下游多处重复手写分支；
   - **③ 前后向线级兼容与 Expand-Contract 演进**：跨进程/前后端序列化命名（`camelCase` / `snake_case`）、缺省值（如 `serde(default)`）、未知枚举变体兜底必须向后兼容；DB Migration 严禁无默认值直接加 `NOT NULL` 列或执行锁表破坏性删改；
   - **④ 错误模型、幂等、取消超时与并发所有权**：显式区分可重试瞬态错误与不可重试终态错误码，写操作定义跨边界幂等键或乐观锁版本号（`revision` / CAS），明确异步取消与锁持有边界（禁跨 I/O 持锁）；
   - **⑤ 契约黄金单测硬门槛（废除“纯接口免测”）**：任何非纯文档的契约代码 PR **必须自带可运行的序列化往返黄金快照单测、旧版缺省报文反序列化兼容单测、契约强类型正反双态单测或 Migration 实跑校验**（且严禁用 `#[ignore]` / `.skip` 空壳糊弄）；
   - **⑥ 未完成能力零外泄围栏**：所有 `TODO(stub)` 桩代码与未完入口必须严密收束在默认 `false` 的 Feature Flag 围栏内，确保主干随时可安全封版。
