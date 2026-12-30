# 05 · 瞬态快照封版、四维完备性实机「一图一测」与策略解耦发布 SOP

## 一、 封版隔离原则：锁 `FREEZE_SHA` 不锁 `main`，发完即焚
1. **统一基于最新 `origin/<主干>` 拉起外部发版 Worktree**：每次发版必须先 `git fetch origin` 并显式传 `--base origin/<主干>` 拉起 `release/vX.Y.Z` 外部 Worktree（`init-matrix` 首次运行会自动拦截落后于远端主干的过期本地分支）。日常无需锁死 `main`，其他 Worktree 照常合入下一版新功能，物理隔绝未测代码窜入当前安装包（特殊重大版本可传 `--freeze-main` 临时开启 `RELEASE_FREEZE_TAG` 软门禁）。
2. **先对齐全量多清单版本号再打真包**：`scripts/release-preflight.sh sync-version vX.Y.Z` 自动原子对齐 `package.json`（及 `package-lock.json` 双根版本字段）、`Cargo.toml`（独立虚拟 Workspace 版本自动免误伤跳过）与 `Cargo.lock` 本地包版本、`src-tauri/Cargo.toml`、`tauri.conf.json` 及携带版本号的多区域变体配置 `tauri.*.conf.json`、`pyproject.toml`（纯 Go/脚本无清单仓库自动走 `tag_only` 模式），确保编译出的 `.dmg` `Info.plist` 与二进制内嵌版本号 100% 匹配目标 Tag。

## 二、 四维完备性「一图一测」硬门禁（缺一不可）
1. **SemVer 分层增量基线与零孤儿文件追溯（`refs/tags/` 全引用消歧）**：`docs/GOLDEN_JOURNEYS.md` 常驻 `S01..` 黄金主干必测；预发布版（`-alpha`/`-beta`/`-rc`）自动锚定上一任意有效标签为 `DIFF_BASE_TAG`（仅追溯净增量生产文件），跨多轮 RC 晋升正式版自动启用 `rc_promoted_delta`（实机增量锚定同序列最近 `-rc.N`、Release Notes 与 `Gate R2` 残桩扫描仍覆盖 `LAST_STABLE_TAG..HEAD` 全周期，亦支持 `--full-since-stable` 或 `--base-tag`），确保 `DIFF_BASE_TAG..HEAD` 零孤儿改动文件。
2. **纵向持久化重载与边界验证**：UI 与有状态功能除主交互截图外，必须在硬刷新页面、重启 `.app` 或回读数据库后采集独立的 `persistence_evidence`，并记录至少 1 项空值/非法输入 `boundary_check`。
3. **图像像素熵与零报错遥测**：`verify-evidence` 纯标准库校验 PNG 尺寸、压缩信息熵（拦截纯白/纯黑空壳图）、跨功能 SHA-256 去重、时间戳晚于 `record-build`，且 `console_errors / uncaught_exceptions / unexpected_5xx / process_panics` 必须全为 `0`。
4. **独立无状态多模态裁判终审与 3 轮自愈**：`judge` 自动拉起独立无状态多模态裁判（默认 `self` 同端子进程，可选 `cross` 异构验图）看图核验；发现缺陷则在 `release/vX.Y.Z` 内补回归测试修 Bug、跑通 `local-peer-review.sh r1/r2(/r3)` 封账收敛后重打真包复测（满 3 轮未愈返回码 `42` 熔断）。

## 三、 受控分支感知打标（`trunk-first` vs `adaptive`）与建单/资产发布方解耦协同
- **`TAG_POLICY=trunk-first`（配有 `verify-release-ci.*` 等受控主干/维护分支 CI 校验的仓库）**：**严禁对 `release/vX.Y.Z` 直接推 Tag**；常规与预发布一律经 `release-train` PR 先合入主干（或 `release/X.Y` 维护分支）并等待受控分支 `ci.yml` push 全绿后再打 Annotated Tag。
- **`TAG_POLICY=adaptive`（通用仓库）**：主干未漂移时先合入主干再打标；主干已进下一版新功能时直接对实机泡通的 `release/vX.Y.Z` 打标，随后自动提 `release-train` + `skip-release-notes` 回流 PR。
- **建单与资产发布方严格解耦**：单枚推送 `git push origin refs/tags/vX.Y.Z` 后先运行 `scripts/release-preflight.sh publish-plan vX.Y.Z`，将 `CI_CREATES_RELEASE`（谁创建 Release）与 `ASSET_PUBLISHER`（谁签发并发布二进制资产）分开判断，**未显式配置 `local-explicit` 时一律禁止从本机上传、补传、覆盖资产或从本机转正二进制 Release**：
  - `external-deploy`：无论 `CI_CREATES_RELEASE` 为 `true` 或 `false`，业务仓只提交源码、验收、双语发布说明和 Tag（允许无附件文案或草稿，严禁上传、补传 `SHA256SUMS.txt`、覆盖、本机转正或把 QA 报告写入公开正文），远端缺包时报告待外部部署方分发；
  - `ci-workflow`：等待本仓 Tag CI 跑绿并保障预发布标记，严禁本机补传或回退上传本地未签名包；
  - `source-only`：仅发布无附件文本说明；
  - `local-explicit`：仅在项目显式授权且产物通过严格商业验签（非 `unsigned_or_adhoc_warning`）、远端无冲突资产时，使用仓库发布说明建 `--draft` 挂包并 `--draft=false` 公开。

## 四、 Tauri 2 桌面端零抢焦点、免 TCC 权限实机「一图一测」标准底座（`isolated-test` + `tauri-plugin-wdio-webdriver`）

针对 Tauri 2 桌面应用，**严禁在正式发布包中残留测试后门，也无需依赖易抢占鼠标焦点且触发 macOS「屏幕录制 / 辅助功能」TCC 授权弹窗的系统级截屏**，标准采用以下**编译期双轨隔离 + 进程内 W3C WebDriver 内存导出截图与双端 JSONL 遥测**方案：

1. **编译期物理隔离（生产 `.dmg` 0 字节污染，`verify-dmg` `Gate R6` 二进制自动验毒）**：
   在 `src-tauri/Cargo.toml` 中将 `tauri-plugin-wdio-webdriver` 声明为 `optional = true`（该插件 `permissions/default.toml` 为空，不授予前端任何额外 Tauri IPC 权限，亦无需开启 `withGlobalTauri`），仅挂入非默认的 `isolated-test` feature：
   ```toml
   [dependencies]
   tauri = { version = "2", features = ["image-png"] }
   tauri-plugin-single-instance = "2"
   tauri-plugin-wdio-webdriver = { version = "1.5.1", optional = true }

   [features]
   default = []
   isolated-test = ["dep:tauri-plugin-wdio-webdriver"]
   ```
   - **生产真包轨道**：`RELEASE_BUILD_CMD`（如 `pnpm tauri build --bundles dmg`）**绝不启用** `isolated-test`，`verify-dmg` 会自动扫描 `Contents/MacOS/*` 二进制，一旦检出 `TAURI_WEBDRIVER_PORT` 或 `tauri_plugin_wdio_webdriver` 符号即触发 `Gate R6` 硬阻断。
   - **实机验图轨道（严格后置，防覆盖裸二进制）**：**必须先完成纯净生产打包与 `verify-dmg` 哈希封存**，随后再针对同一 `HEAD` SHA 执行 `pnpm tauri build --no-bundle --features isolated-test --config '{"identifier":"<prod.id>.verify.<tag_slug>"}'` 编译挂载生产前端静态产物的受测二进制（严禁用 `dev` 模式 HMR 顶替，且严禁将后编译的 `target/release/<bin>` 裸二进制当作生产发布物上传），完成全套交互与截图取证。

2. **Rust 侧显式动态端口注入与 Fail-Closed 门禁（禁用默认固定 `4445` 端口防多 Worktree 串线）**：
   在 `src-tauri/src/verify_webdriver.rs`（仅 `#[cfg(feature = "isolated-test")]` 编译）中强制从环境变量 `TAURI_WEBDRIVER_PORT` 解析 `1..=65535` 端口并调用 `init_with_port(port)`，缺失或非法时直接报错退出，**绝不回退**插件默认 `4445` 端口：
   ```rust
   #[cfg(feature = "isolated-test")]
   pub fn register<R: tauri::Runtime>(app: &mut tauri::App<R>) -> Result<(), Box<dyn std::error::Error>> {
       let raw = std::env::var(tauri_plugin_wdio_webdriver::PORT_ENV_VAR)
           .map_err(|_| "isolated-test requires explicit TAURI_WEBDRIVER_PORT")?;
       let port: u16 = raw.trim().parse()
           .map_err(|_| format!("invalid TAURI_WEBDRIVER_PORT: {raw}"))?;
       if port == 0 {
           return Err("TAURI_WEBDRIVER_PORT must be in 1..=65535".into());
       }
       app.plugin(tauri_plugin_wdio_webdriver::init_with_port(port))?;
       Ok(())
   }
   ```

3. **运行时三隔离启动协议（防 `single-instance` 秒退与宿主机真实数据污染）**：
   - **动态回环端口预留与 `/status` 探活**：启动前先在 `127.0.0.1:0` 绑定临时端口获取空闲端口号传入 `TAURI_WEBDRIVER_PORT`，拉起受测进程后轮询 `GET http://127.0.0.1:<port>/status` 直至返回 JSON `value.ready === true`。
   - **编译期动态覆写 `identifier` 破解单实例锁**：Tauri 2 的 `tauri::generate_context!()` 在**编译期**将 `identifier` 静态烘焙进二进制（已编译产物运行时不解析 `--config` 参数），且 `tauri-plugin-single-instance` 在 macOS 上通过 `/tmp/{identifier}_si.sock` 判重——若宿主机正开着正式版 App，同 ID 受测进程会静默退出 `0`；因此编译受测二进制时必须通过 Tauri CLI `--config '{"identifier":"<prod.id>.verify.<tag_slug>"}'`（或编译环境变量 `TAURI_CONFIG`）注入独立 Bundle ID。
   - **沙箱 `HOME` 与测试钥匙串隔离**：将受测进程 `HOME` 指向 `.wt-meta/release-qa/vX.Y.Z/isolated-home`（隔离本地 SQLite/配置目录），系统 Keychain 访问在 `isolated-test` 下自动切换独立测试 service 前缀。

4. **进程内免权限截图、硬刷新持久化、双端 JSONL 遥测与可选鉴权 MCP 封装**：
   - **零抢焦点截图与持久化取证**：通过 W3C WebDriver 标准端点驱动真实 DOM 点击与输入，调用 `POST /session/:id/refresh`（或重启受测进程重连同一 `isolated-home`）验证状态持久化，并调用 `GET /session/:id/screenshot`（或 `/session/:id/element/:eid/screenshot`）直接从进程内 `WKWebView` 渲染缓冲区导出 PNG 落盘至 `.wt-meta/release-qa/vX.Y.Z/evidence/*.png`——**后台静默执行、不移动物理鼠标、不弹窗索要 macOS 录屏权限**。
   - **前后端双端遥测归零**：通过 `/session/:id/execute/sync` 读取前端注入的 `console.error` / `uncaught_exceptions` 计数器，同时解析受测实例写入 `isolated-home` 的 Rust 结构化 JSONL `app_log`（统计 `ERROR` 条数）与进程 `stderr` `panic` 计数，如实填入 `matrix.json` 的 `telemetry`。
   - **可选本地鉴权 Trace Proxy + 双 MCP 进阶封装**：大型 Tauri 项目可在随机 `127.0.0.1:0` 端口前置一层白名单 W3C Trace Proxy（校验 `0600` 连接文件中的随机 Token + `timingSafeEqual`，自动记录 `trace.jsonl`），向上挂载受控版 `mcp-tauri-automation`（禁用不受控 `launch_app` 与 `execute_tauri_command`，锁定 `screenshotDir`）与只读日志证据 MCP（`read_backend_log` / `get_trace` / `get_scenario_evidence`），供编码与验图 Agent 直接以结构化 MCP 工具走查取证。

5. **远端独立商业签名与部署仓协同（`ASSET_PUBLISHER=external-deploy`，Apple `.p12` 私钥零本地落地）**：
   若团队将 Apple Developer `.p12` 证书、Apple 公证凭据、系统扩展打包或 Universal 双架构构建隔离在独立部署仓流水线中：
   - **业务仓边界**：配置 `DEFAULT_RELEASE_ASSET_PUBLISHER="external-deploy"`（升级时由 `yh-wf.py apply` 自动保留不回退）；本地第 3 步先用无私钥本地构建 + `isolated-test` 完成全套四维实机验收（`verify-dmg` 默认以本地 QA 角色记录到 `LOCAL_QA_SHA256SUMS.txt`，不生成可对外分发的 `SHA256SUMS.txt`）；第 6 步仅提交源码/版本变更、双语发布说明并推送固定版本 Annotated Tag（保留现有实机门禁、预发布标识校验与路径 B 回流流程），对 GitHub Release 附件的写操作严格为 0（禁止上传、补传、覆盖、从本机 `--draft=false` 转正或把 `RELEASE_VERIFICATION.md` 贴入公开正文）。
   - **独立部署仓边界**：由部署方按业务仓交接的固定版本 Tag 与完整提交 SHA 执行正式签名、Apple 公证与校验清单生成，并将同一份正式安装包与校验文件发布至官网与 GitHub Release。若远端正式资产尚未到位或构建失败，业务仓仅报告待外部分发；正式资产发布后，业务仓可按需下载到本地临时目录执行只读复验 `scripts/release-preflight.sh verify-dmg vX.Y.Z <signed.dmg> --remote-official`（强制严格证书验签 + `Gate R6` 二进制验毒，仅记入本地审计文件 `REMOTE_VERIFIED_SHA256SUMS.txt`，绝不回传覆盖远端 Release 资产）。
