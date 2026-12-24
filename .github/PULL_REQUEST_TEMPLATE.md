## 变更摘要（首行使用祈使句简述核心目的）


## 变更分类与左移评审凭证
- 关联 Issue / Spec 路径：Closes #
- 变更类型（保留唯一适用项）：`feat`
  <!-- 可选值: feat | bugfix | refactor-pure | contract-spine | mechanical-codemod | hotfix | release -->
- 编码模型 vs 本地异构评审模型：`<!-- 例如 Generator: Claude -> Local Reviewer: Codex (R1/R2/R3 Approved) -->`

## 声明修改边界（Declared File Bounds）
```text
# 取消下方注释并列出本 PR 允许修改的目录或精确文件路径（每行一个）：
# src/orders/
# tests/orders/
```

## 本地左移封账与滚动合入自检清单
- [ ] 核心手写业务逻辑新增在 250 行以内（受开关隔离新子域上限 400 行），且本层单独合入主干可正常编译并通过全量测试
- [ ] 已在本地通过 `scripts/local-peer-review.sh` 异构封账评审（`APPROVED` 快照 SHA）：`________`
- [ ] 若为 `bugfix`：已包含稳定复现原缺陷的回归测试（撤销修复代码该测试必败）
- [ ] 若为 `refactor-pure`：外部可观测行为 100% 等价，且未修改、重命名或删除既有测试文件
- [ ] 若为 `contract-spine`（或触碰共享 Schema / Migration / Proto / OpenAPI / Tauri IPC 权限）：已通过 `contract-r1` 六维契约深审、补齐序列化往返与缺省兼容黄金单测，并挂载 `contract-spine` 标签走 `posture:stack-ready` 交人类拍板
