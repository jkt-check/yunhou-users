---
name: ship-release
description: 在瞬态 release/vX.Y.Z Worktree 中锚定 FREEZE_SHA，全自动完成自适应版本号同步、真包/DMG 挂载、四维完备性实机一图一测、最多 3 轮带独立封账评审的自愈修复、自适应双路径打标回流与 GitHub Release 发布。
---

请针对用户指定的目标版本号 `vX.Y.Z`（若用户传 `patch` / `minor` / `major`，先读取最新正式 Tag 自动推算目标 `vX.Y.Z`；可选参数 `--freeze-main`），**全程无人值守全自动推进到底**（不设机械的人工确认停顿；仅在触发退出码 `42` 连续 3 轮自愈熔断、回流主干发生代码冲突或检测到破坏性单向门故障时停机呼叫人类）：

1. **瞬态 `release/vX.Y.Z` 远端最新快照隔离校验（T0 强校验 `origin/<主干>`，防过期本地主干漏提交）**：
   - 加载 `source .wt-meta/env.sh`（若存在）。核对当前分支必须为 `release/vX.Y.Z`（若当前仍在 `main`/`master`，立即停止并按客户端指引**先 `git fetch origin` 再显式基于最新 `origin/<主干>`** 创建外部瞬态 Worktree：`git fetch origin && wt switch -c release/vX.Y.Z --base origin/<主干> --no-cd -x cursor -- .` 或 `git fetch origin && wt switch -c release/vX.Y.Z --base origin/<主干> -x agy`，Antigravity 桌面端运行 `git fetch origin && wt switch -c release/vX.Y.Z --base origin/<主干> --no-cd` 后从 Projects 打开该目录运行 `/ship-release vX.Y.Z`，杜绝基于落后的本地 `main`/`master` 切出发版分支）。
   - **可选主干软封锁**：仅当用户显式传入 `--freeze-main` 时，执行 `gh variable set RELEASE_FREEZE_TAG --body "vX.Y.Z"`（并在第 6 步结束或熔断时执行 `gh variable delete RELEASE_FREEZE_TAG` 解锁）；默认绝不锁 `main`，允许其他 Worktree 照常合入下一版新功能。

2. **预检建账（SemVer 分层增量基线 + `refs/tags/` 消歧）、黄金主干冷启动与版本/发版文档对齐**：
   - 运行 `scripts/release-preflight.sh init-matrix vX.Y.Z`（首次执行自动校验 `FREEZE_SHA` 未落后于最新 `origin/<主干>`——若触发「发版基线过期阻断」且用户未指定锁定历史快照，立即自动执行 `git fetch origin && git rebase "origin/<主干>"` 对齐最新远端主干后重跑 `init-matrix`；所有标签对比强制走完整引用 `refs/tags/<tag>` 防同名分支歧义）：
     - **预发布版（`-alpha.N` / `-beta.N` / `-rc.N`）**：自动以现存最高前置有效标签为 `DIFF_BASE_TAG` 与 `NOTES_START_TAG`（`prerelease_delta`，仅追溯上一预发布/正式版以来的净增量生产文件 + 常驻黄金主干）；
     - **跨 RC 晋升正式版（`vX.Y.Z` 且存在同序列 `vX.Y.Z-rc.N`）**：自动启用 `rc_promoted_delta`，实机增量矩阵锚定最近 `vX.Y.Z-rc.N`（支持零业务代码改动的纯净 RC 转正，同时仍对 `LAST_STABLE_TAG..HEAD` 全周期扫描 `Gate R2` 残桩与迁移告警，并将 `NOTES_START_TAG` 锚定上一正式版 `LAST_STABLE_TAG`；若需强制全量重测可传 `--full-since-stable` 或 `--base-tag <tag>`）；
     - 同时读取输出的 `TAG_POLICY`（`adaptive` 或 `trunk-first`）、`CI_CREATES_RELEASE` 与 `DOC_COVERAGE_SCRIPT`。
   - 若输出提示 `GOLDEN_STATUS=MISSING_NEEDS_INIT`（首次发版尚无 `docs/GOLDEN_JOURNEYS.md`），立即扫描应用顶层路由、桌面窗口入口或 CLI 核心子命令，创建 `docs/GOLDEN_JOURNEYS.md`（使用 `### S01: <核心链路名>` 标题格式固化 3–5 条黄金冒烟主链路：冷启动、核心鉴权/主页加载、核心创建保存与持久化回读、关键配置导出）。
   - **打包前同步版本号与项目专属发版文档门禁（严禁触碰受保护根 `AGENTS.md`）**：运行 `scripts/release-preflight.sh sync-version vX.Y.Z`；若仓库存在项目级发版文档覆盖脚本或发版附属清单（如 `DOC_COVERAGE_SCRIPT=scripts/release-doc-coverage.mjs` 或 `.claude/skills/release/SKILL.md`），立即以 `--base "$NOTES_START_TAG"` 生成覆盖清单并补齐 `CHANGELOG.md`、`RELEASE_NOTES*.md`、`docs/` 等要求文件（**严禁修改受 `Gate 1` 保护的根 `AGENTS.md` / `REVIEW.md` / `.github/**`**），并在本地跑通该文档覆盖校验脚本确保零漏项。若产生了清单或发版文档变更，立即 `git add && git commit -m "chore(release): prepare vX.Y.Z"` 并重跑一次 `scripts/release-preflight.sh init-matrix vX.Y.Z` 刷新基线。

3. **全量生产构建与零 Mock 真实产物拉起（严禁用 `dev` 模式或 Mock 顶替）**：
   - 执行 `scripts/release-preflight.sh record-build vX.Y.Z`（跑通 `AGENTS.md` 中的 `RELEASE_BUILD_CMD` 全量测试与生产打包，生成构建时间戳印章）。
   - 按项目真实交付形态拉起实机环境：
     - **macOS 桌面端（`.dmg` / Tauri 2 双轨零污染 / Electron / 原生）**：生产构建严禁开启测试插件；若本地产出 `.dmg`，执行 `scripts/release-preflight.sh verify-dmg vX.Y.Z <path/to/app.dmg>`（静默挂载核验 `Info.plist` 版本号、`codesign` 签名与 `Gate R6` 二进制零测试后门污染，并将 `.app` 提取至 `.wt-meta/release-qa/vX.Y.Z/staged-app/`）。若为已接入 `isolated-test` + `tauri-plugin-wdio-webdriver` 的 **Tauri 2** 应用，按 `05-release-and-versioning.md` 第四节在构建受测二进制时通过 Tauri CLI 编译期 `--config '{"identifier":"<prod.id>.verify.<tag_slug>"}'`（或 `TAURI_CONFIG`）烘焙独立 Bundle ID（防 `tauri-plugin-single-instance` `/tmp/{id}_si.sock` 冲突秒退，切勿误把 `--config` 当作已编译二进制的运行时参数），再注入独立沙箱 `HOME`（`.wt-meta/release-qa/vX.Y.Z/isolated-home`）与动态 `127.0.0.1:0` `TAURI_WEBDRIVER_PORT` 拉起同一 `HEAD` SHA 的受测进程并轮询 `/status` 就绪；其余桌面应用直接拉起提取出的真实 `.app`。
     - **Web / 全栈应用**：以 Production 模式在 `.wt-meta/env.sh` 隔离端口 `$PORT` 启动生产产物与真实本地 DB/容器。
     - **纯 Go / API 服务**：启动编译出的生产二进制并完成健康探活；**纯 CLI / 脚本仓库**：在干净的 `mktemp -d` 沙箱目录按真实安装形态调用。

4. **四维完备性「一图一测」执行与独立无状态多模态验图**：
   - 补全 `.wt-meta/release-qa/vX.Y.Z/matrix.json`（设置 `tested_sha` 为当前 `HEAD` SHA）：必须覆盖 **全部 `S01..` 黄金主链路** + **100% 映射 `scope.json` 中的每一个 `changed_prod_files`（零孤儿改动文件）**。
   - 像真实用户一样逐项实机运行并留存证据至 `.wt-meta/release-qa/vX.Y.Z/evidence/`：
     - **Tauri 2 首选（进程内零抢焦点、免 macOS TCC 录屏权限）**：通过 `isolated-test` + `tauri-plugin-wdio-webdriver` 的 W3C WebDriver 端点（或仓库内置的鉴权 Trace Proxy + `mcp-tauri-automation` / 只读日志证据 MCP）在进程内驱动真实 DOM 交互、调用 `POST /session/:id/refresh`（或重启受测实例重连同一 `isolated-home`）验证状态持久化，并调用 `GET /session/:id/screenshot`（或 `/element/:id/screenshot`）从 `WKWebView` 内存直接导出渲染 PNG 截图（全程不移动物理鼠标、不弹窗索要 macOS 录屏权限），同时汇总前端错误计数与 Rust 结构化 JSONL `app_log` / `stderr` `panic` 计数写入 `telemetry`；**未接入该插件的存量原生 macOS / 旧版 Tauri 兜底**使用 macOS 无障碍树 + 窗口级静默捕获（`osascript` + `screencapture -x -o -l <CGWindowID>` 或 `Peekaboo` CLI/MCP）；**Web 应用**优先使用 `/ce-dogfood` 或 `/ce-test-browser`；**Electron** 使用 Playwright `_electron` / CDP；**后端/CLI** 落盘真实请求响应/终端快照回执 JSON。
     - **每项 `PASS` 必须具备**：① `primary_evidence`（UI 类必为真实渲染 `.png` 截图）；② `persistence_evidence`（UI/有状态接口必须在**硬刷新页面、重启 `.app` 窗口或重查数据库后**采集独立持久化证据，严禁与主截图共用同一文件）；③ `boundary_check`（至少 1 次空值/非法输入边界验证不崩溃）；④ `telemetry` 零报错记录（`console_errors`、`uncaught_exceptions`、`unexpected_5xx`、`process_panics` 全为 `0`）。内部功能一律禁止跳过（仅真实第三方扫码/短信/硬件外设可按白名单申报 `SKIP_EXTERNAL` 并附拦截前截图与自动化契约测试）。
   - 取证与遥测采集完毕后，先优雅关闭受测 `.app` / WebDriver 会话 / 临时验证服务进程并卸载临时挂载的 `.dmg`（避免后台进程在只读盲审期间继续刷写运行时状态），再依次运行硬门禁与独立无状态多模态验图：
     `scripts/release-preflight.sh verify-evidence vX.Y.Z && scripts/release-preflight.sh judge vX.Y.Z`（若退出码为 `3` 属 CLI 瞬时限流，直接重试 `judge`）。

5. **最多 3 轮带独立封账代码评审的自动修 Bug 自愈闭环**：
   - 若实机测试、`verify-evidence` 或 `judge` 发现缺陷（且未触发退出码 `42`）：
     1. 定位根因，在 `release/vX.Y.Z` 分支编写修复代码并**强制补写一条覆盖该缺陷的自动化回归测试**（若本次封版捕获了非平凡疑难缺陷需沉淀经验，须在 `git commit` 提审 `r1` 前调用 `/ce-compound mode:headless` 并执行根受保护文件防污守卫，严禁触碰 `AGENTS.md` / `CONCEPTS.md`），`git commit` 提交；
     2. **封版修 Bug 严禁免审（遵循补测零请示收敛）**：确认受测应用与临时验证服务已停止后，立即运行 `scripts/local-peer-review.sh r1`（遇退出码 `1` 静默独立 commit 跑 `r2` 及收敛态 `r3`，严禁因补单测中途弹窗请示或擅自 `reset`；仅触发退出码 `42` 时停机交人类裁决）；
     3. 代码获 `APPROVED` 后，依次重跑 `init-matrix`、`record-build`（及 `verify-dmg`）重打最新真包，更新受影响项（含本次修复新增涉及的生产文件）与黄金主干的实机截图，再跑 `verify-evidence` 与 `judge`（连续满 3 轮未愈触发退出码 `42` 时，若开启过 `--freeze-main` 先执行 `gh variable delete RELEASE_FREEZE_TAG 2>/dev/null || true` 解锁主干，再立即停机保留现场）。

6. **受控分支感知打标（`trunk-first` vs `adaptive`）、`.dmg` 挂包转正与发完即焚清理**：
   - **6A · 锁定 `TAG_TARGET_SHA`（自动适配 `TAG_POLICY=trunk-first` 受控主干打标门禁与常规双路径）**：
     执行 `git fetch origin --tags` 读取最新远端主干 `LATEST_TRUNK_SHA="$(git rev-parse origin/<主干>)"`、`CANDIDATE_SHA="$(git rev-parse HEAD)"`，以及 `scope.json` 中的 `FREEZE_SHA`、`NOTES_START_TAG`、`TAG_POLICY` 与 `CI_CREATES_RELEASE`：
     - **发版 PR 标签安全自检**：提交发版 PR 前核查 `git diff --name-only "$FREEZE_SHA" "$CANDIDATE_SHA"` 原则上不得包含 `Gate 1` 受保护路径；仅当尚未解耦的存量仓库被既有单测强制要求同步根 `AGENTS.md` 内的纯版本号行（经 `git diff "$FREEZE_SHA" "$CANDIDATE_SHA" -- AGENTS.md` 确认仅改动版本号字面量）时，方可同时附加 `--label "allow-governance-edit"`。
     - **路径 A0（无清单仓库且零代码修改，`CANDIDATE_SHA == FREEZE_SHA`）**：无需提 PR，令 `TAG_TARGET_SHA="$FREEZE_SHA"`、`NEED_FORWARD_SYNC=0`。
     - **路径 A1（`LATEST_TRUNK_SHA == FREEZE_SHA` 且 `CANDIDATE_SHA != FREEZE_SHA`，或 `TAG_POLICY == trunk-first` 强制受控分支先合入再打标）**：
       - **若 `TAG_POLICY == trunk-first`（仓库配有 `verify-release-ci.*` 等受控分支 CI 证据校验，严禁走路径 B 直接对 `release/vX.Y.Z` 推 Tag！）且期间主干已前进（`LATEST_TRUNK_SHA != FREEZE_SHA`）**：若主干新提交可纳入本版，先 `git rebase "origin/<主干>"` 并删除 `scope.json` 重跑第 2–4 步（重新 `init-matrix`、`record-build`、刷新新 `HEAD` 实机截图证据、`verify-evidence` 与 `judge`，确保截图时间戳与新 `HEAD` 构建印章严格自洽）；若主干已合入下个大版本不可混入的特性，则保持本地分支仍检出在 `release/vX.Y.Z` 不变，直接将候选提交推送/合入远端受控维护分支 `git push origin HEAD:refs/heads/release/X.Y`（满足 `^release/[0-9]+\.[0-9]+$`），等待该受控分支 `ci.yml` push 全绿后对其打标。
       - 推送 `git push -u origin release/vX.Y.Z`，创建正式 PR（标题 `chore(release): vX.Y.Z`，按 `git diff --name-only "origin/<主干>...HEAD"` 精确填妥 `Declared File Bounds`，添加标签 `release-train`，若仅含版本号与发版文档变更（无封版期代码修复）则加 `skip-release-notes`），待 `governance-and-verify` 及仓库全部必过 PR 检查（含发版文档覆盖检查）绿灯后执行 `gh pr merge #<PR号> --squash` 并 `git push origin --delete release/vX.Y.Z 2>/dev/null || true`（保持当前 Worktree 本地 `HEAD` 不切回主干，切勿传 `--delete-branch`）；合并成功后 `git fetch origin`、校验 `git diff --quiet HEAD "origin/<主干>"` 确认字节树 100% 一致，**若 `TAG_POLICY == trunk-first` 还须轮询确认合入后 `origin/<主干>` 最新提交上的 `ci.yml` push 工作流跑绿**，随后令 `TAG_TARGET_SHA="$(git rev-parse origin/<主干>)"`、`NEED_FORWARD_SYNC=0`（仅在 `TAG_POLICY == adaptive` 且 `gh pr merge` 因最后一秒其他 Worktree 插队被拒止时，方可执行 `gh pr close #<PR号> 2>/dev/null || true` 转入路径 B）。
     - **路径 B（仅限 `TAG_POLICY == adaptive` 且主干已有并行新功能合入，`LATEST_TRUNK_SHA != FREEZE_SHA` 且 `CANDIDATE_SHA != FREEZE_SHA`）**：**绝不先合入主干再打标，也绝不在挂包转正前切分支覆盖本地构建产物**！先 `git push -u origin release/vX.Y.Z` 将纯净候选提交锚定至远端，令 `TAG_TARGET_SHA="$CANDIDATE_SHA"`、`NEED_FORWARD_SYNC=1`，立即进入 6B 完成打标与挂包发布。
   - **6B · 单枚推送 Annotated Tag + 自适应协同远端 Tag Release 工作流 / 本地 Draft 挂包转正**：
     1. 若 `vX.Y.Z` 含预发布后缀（`-rc.` / `-alpha.` / `-beta.`）则设 `PRERELEASE_FLAG="--prerelease"`，否则设为空；执行 `git tag -a vX.Y.Z "$TAG_TARGET_SHA" -m "Release vX.Y.Z"` 并单枚推送 `git push origin "refs/tags/vX.Y.Z"`（用本地认证身份唤醒远端所有 Tag 构建工作流）；
     2. **分支一（`CI_CREATES_RELEASE == true`，如仓库自带 `desktop-release.yml` 在 Tag 推送后校验 CI 并自动创建 GitHub Release）**：**严禁在本地抢跑 `gh release create --draft` 与远端工作流撞车**！立即通过 `gh run list` / `gh run watch` 盯紧该 Tag 工作流及下游独立商业签名部署流跑绿并创建好 GitHub Release（**预发布防误标保护**：若 `vX.Y.Z` 含 `-alpha.` / `-beta.` / `-rc.`，立即核查 `gh release view vX.Y.Z --json isPrerelease -q .isPrerelease`，若远端工作流未自动置为 `true` 则立即执行 `gh release edit vX.Y.Z --prerelease=true` 防止预发布版误抢占 Latest 正式版自动更新通道）；待远端正式签名 `.dmg`（含多区域/通用包及 `.sha256`）全部挂载至 Release 后，使用 `gh release download vX.Y.Z --pattern "*.dmg" --pattern "*.sha256" -D <临时目录>` 下载复核哈希并执行 `REQUIRE_STRICT_CODESIGN=1 scripts/release-preflight.sh verify-dmg vX.Y.Z <远端签名.dmg>` 完成二次验签与 `Gate R6` 二进制验毒，将 `.wt-meta/release-qa/vX.Y.Z/SHA256SUMS.txt` 补传至该 Release；
     3. **分支二（`CI_CREATES_RELEASE == false`，标准本地受控草稿挂包流）**：执行 `gh release create vX.Y.Z --verify-tag --target "$TAG_TARGET_SHA" --draft ${PRERELEASE_FLAG} --generate-notes ${NOTES_START_TAG:+--notes-start-tag "$NOTES_START_TAG"} --title "vX.Y.Z" --notes "$(cat .wt-meta/release-qa/vX.Y.Z/RELEASE_VERIFICATION.md)"`；上传本地已验签产物与 `SHA256SUMS.txt`（若有独立远端签名流则待其产出后下载执行 `REQUIRE_STRICT_CODESIGN=1 verify-dmg` 二次验签与 `Gate R6` 验毒后再 `--clobber` 上传），核实无误后执行 `gh release edit vX.Y.Z --draft=false` 正式公开。
   - **6C · 路径 B 主干前向回流同步与发完即焚清理**：
     - 若 `NEED_FORWARD_SYNC=1`：基于最新 `origin/<主干>` 切出 `git checkout -B chore/sync-release-vX.Y.Z "origin/<主干>"`，执行 `git cherry-pick -x --no-merges --empty=drop "${FREEZE_SHA}..${CANDIDATE_SHA}"` 将封版期 Bug 修复、回归测试与最新版本号回流主干，按 `git diff --name-only "origin/<主干>...HEAD"` 填妥 `Declared File Bounds` 并挂 `--label "release-train" --label "skip-release-notes"` 提正式 PR，通过 `/ce-babysit-pr #<PR号> mode:pipeline` + `gh pr merge #<PR号> --squash` 合入主干后执行 `git push origin --delete chore/sync-release-vX.Y.Z release/vX.Y.Z 2>/dev/null || true`（若 cherry-pick 遇同文件代码冲突，提单挂 `escalate:human` 标签通知人类处理，绝不静默丢弃修复）。
     - 若开启了 `--freeze-main` 则执行 `gh variable delete RELEASE_FREEZE_TAG` 解锁主干；输出正式 Release 链接及主控目录回收指令（`git -C <主仓库> pull --ff-only --tags && wt remove release/vX.Y.Z`）。
