# Google OAuth 2.0 登录 — 跨端对接交付文档（Website / BFF / Kaya 桌面端）

> 面向 **Website / BFF（`yunhou-website`）**、**Kaya 桌面端（`yunhou-terminal`）** 与 **部署运维（`yunhou-deploy`）** 的联合实施文档。
>
> 后端契约已在 `yunhou-users` 分支 `feat/google-support`（worktree `.worktrees/google-support`）实现并完成单元/编译验证；各消费端按本契约并行改造后即可联调上线。

---

## 1. 概述与核心决策

- **适用范围（仅国际版 `intl`）**：
  - 本次 Google 登录**仅上线国际站**：Prod `https://yunhou.ai`（API `https://api.yunhou.ai`）、Staging `https://staging.yunhou.ai`（API `https://api-staging.yunhou.ai`），统一使用 `app_id = "intl-website"`。
  - **国内版（`cn`，`yunhouai.com`）不上 Google 登录**：不展示 Google 登录按钮、不在 DB 配置 `apps.config.oauth_providers.google`（请求 `/auth/google/*` 会直接返回 `404`）。
- **无状态回调子路径（关键架构决策）**：
  - 国际站自此同时存在 **GitHub** 与 **Google** 两个 OAuth 登录入口。
  - Kaya 桌面端会直接拉起系统浏览器访问 `api.yunhou.ai/auth/google/redirect`，不会先访问 `yunhou.ai` 网页，因此无法靠 `sessionStorage` 传递当前使用的 provider。
  - 为避免 Web 端和桌面端桥接页在第一跳 `?code=&state=` 时分不清该转发到 `/auth/github/callback` 还是 `/auth/google/callback`，Google **统一使用独立回调子路径**：
    - **Web 端回调页**：`/auth/callback/google`
    - **桌面端桥接页**：`/auth/kaya-bridge/google`
    - **桌面端 OS Deep-Link**：`kaya-intl://auth/google-callback`（Prod）/ `kaya-intl-dev://auth/google-callback`（Staging）
- **Nginx 无需改动**：`yunhou-deploy/ops/nginx/gateway.intl*.conf` 仅将 `^/auth/(me|session|logout)$` 反代给 `website-bff`，其余所有 `/auth/*`（包括 `/auth/callback/google`、`/auth/kaya-bridge/google`）全部回落到静态 SPA，由 React Router 接管。

---

## 2. 后端接口契约（`yunhou-users`）

路由挂载在公开限流器 `publicLimiter`（10 次/秒，突发 20 / IP）下，无需鉴权，与 `/auth/github/*`、` /auth/wechat/*` 共用同一个 `OAUTH_STATE_SECRET`（HMAC-SHA256，5 分钟有效，带单次 nonce 防重放）。

### 2.1 `GET /auth/google/redirect`

发起 Google OAuth 登录的入口。

**Query 参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `app_id` | 是 | 消费端 App ID（国际站 Web 与 Kaya 均传 `intl-website`） |
| `redirect_uri` | 是 | Google 授权完成后 Yunhou 回跳的页面 URL，必须**精确匹配** DB `apps.config.oauth_providers.google.callback_urls` 中的某一项（无尾斜杠） |

**成功响应（`302 Found`）**：
跳转至 Google 授权页：
```text
https://accounts.google.com/o/oauth2/v2/auth
  ?client_id=<google_client_id>
  &redirect_uri=<encoded_redirect_uri>
  &response_type=code
  &scope=openid+email+profile
  &state=<HMAC_state>
  &prompt=select_account
```

**错误响应（JSON）**：

| HTTP | `message` | 触发条件 |
|---|---|---|
| 400 | `missing app_id` | 缺少 `app_id` |
| 400 | `missing redirect_uri` | 缺少 `redirect_uri` |
| 400 | `redirect_uri not in callback_urls whitelist` | `redirect_uri` 不在白名单 |
| 404 | `app not found` | `app_id` 不存在或已停用（防枚举统一 404） |
| 404 | `google login not configured` | 该 App 未配置 `oauth_providers.google`（国内版 `cn` 必命中此项） |
| 500 | `failed to read app config` / `failed to build authorize url` | 内部配置解析或签发异常 |

### 2.2 `GET /auth/google/callback`

接收 Google 授权码（经由 Web `/auth/callback/google` 或桥接页 `/auth/kaya-bridge/google` 转发），在服务端完成 code 换 token、拉取用户信息并签发 Yunhou JWT。

**Query 参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `app_id` | 是 | 需与 `/redirect` 时一致 |
| `code` | 是（授权成功时） | Google 返回的授权码 |
| `state` | 是 | `/redirect` 签发的 HMAC state |
| `error` / `error_description` | 否（用户拒绝时） | Google 返回的授权错误，如 `access_denied` |

**成功响应（`302 Found`）**：
跳转回 `state` 绑定的白名单 `redirect_uri`，在 **URL Fragment** 中携带 Yunhou 凭据（fragment 不会发送到服务器或 Referer 头）：
```text
<redirect_uri>#token=<yunhou_access_token>&refresh_token=<yunhou_refresh_token>&user_id=<uuid>&has_access=<true|false>
```

**错误 302 Fragment 路径（`state` 与 `app_id` 验证通过后）**：

| 场景 | 重定向目标与 Fragment |
|---|---|
| Google 侧授权拒绝（`?error=access_denied...`） | `<redirect_uri>#error=<error>&error_description=<desc>` |
| Google 上游失败（`POST oauth2.googleapis.com/token` 失败、`GET /v1/userinfo` 失败或缺失 `sub`） | `<redirect_uri>#error=auth_failed&reason=google_upstream` |
| `AuthService.LoginWithProfile` 预期拒登 | `<redirect_uri>#error=auth_failed&reason=<app_not_found\|app_disabled\|user_not_found\|user_suspended>` |

**错误 JSON 路径（`state` 无法验证 / 缺参 / App 异常）**：

| HTTP | `message` | 触发条件 |
|---|---|---|
| 400 | `authorization failed` | Google 带 `?error=...` 但 `state`/`app_id` 缺失或无效（不回显未校验的外部参数） |
| 400 | `missing app_id` / `missing code or state` | 必填参数缺失 |
| 400 | `invalid state` | state 签名错误、过期（>5m）或 nonce 重放 |
| 400 | `invalid callback index` | callback 白名单缩减导致索引越界 |
| 404 | `app not found` / `google login not configured` | App 不存在或未配置 Google |
| 500 | `invalid app config` / `exchange code` / `fetch profile` / `login failed` | 内部异常 |

### 2.3 身份主键、邮箱合并安全与 `intl` 埋点

1. **身份主键**：`social_identities.provider = "google"`，`provider_uid = "google_" + sub`（已由 `001_init.sql` CHECK 约束放行，无 DB 迁移）。
2. **邮箱合并防劫持**：仅当 Google `/v1/userinfo` 返回 `email_verified == true` 时才写入 `Email` 并触发同邮箱合并；`email_verified != true` 时 `Email` 置空，绝不合并既有用户。
3. **跨 Provider 合并（GitHub ↔ Google）**：若同一用户先前用 GitHub 登录（且邮箱已验证），再用**同一已验证邮箱**的 Google 登录，服务端自动关联到同一 `user_id`，保留已有订阅与额度，不重复发试用、不重复发注册事件。
4. **首次注册与 PostHog 埋点**：全新用户首次通过 Google 登录时，自动 best-effort 发放 7 天 `trial` 订阅，并在 PostHog 国际版触发：
   - `signup_completed`：`region: "intl"`, `auth_provider: "google"`, `app_id`, `environment`
   - `trial_started`：`region: "intl"`, `plan_id: "trial"`, `entitlement_type: "trial"`, `trial_days: 7`, `environment`
5. **硬安全边界**：
   - `client_secret` 仅存在于 `yunhou-users` DB，GET `/apps*` 响应脱敏为 `"***"`，BFF/Website/桌面端永远拿不到。
   - Google 换回的 `access_token` 仅在服务端内存调用一次 `/v1/userinfo` 后立即丢弃；Google `refresh_token` / `id_token` 直接丢弃。

---

## 3. 各环境回调白名单（GCP 与 DB 逐字符一致）

以下 URI 末尾均**不能带斜杠 `/`**；GCP Console **Authorized redirect URIs** 与 DB `apps.config.oauth_providers.google.callback_urls` 必须逐字符匹配：

### Intl Prod（`app_id = intl-website`）
```text
https://yunhou.ai/auth/callback/google
https://www.yunhou.ai/auth/callback/google
https://yunhou.ai/auth/kaya-bridge/google
https://www.yunhou.ai/auth/kaya-bridge/google
```

### Intl Staging（`app_id = intl-website`）
```text
https://staging.yunhou.ai/auth/callback/google
https://staging.yunhou.ai/auth/kaya-bridge/google
```

### 本地开发（`yunhou-website` Vite 默认端口 `3000`）
```text
http://localhost:3000/auth/callback/google
http://localhost:3000/auth/kaya-bridge/google
```

> **GCP 控制台建议**：
> - 建议创建两套 OAuth 2.0 Web Client：`yunhou-intl-prod`（仅填 Prod 4 条）与 `yunhou-intl-staging`（填 Staging + 本地开发 4 条）。
> - **Authorized JavaScript origins** 留空即可（纯服务端重定向流）。
> - Consent Screen 的 **Authorized domains** 填写 `yunhou.ai`；仅申请基础 scope `openid`、`email`、`profile`。

**写入 DB 配置模板（`PATCH /admin/apps/intl-website`）**：
```json
{
  "config": {
    "oauth_providers": {
      "google": {
        "client_id": "<GOOGLE_CLIENT_ID>",
        "client_secret": "<GOOGLE_CLIENT_SECRET>",
        "callback_urls": [
          "https://yunhou.ai/auth/callback/google",
          "https://www.yunhou.ai/auth/callback/google",
          "https://yunhou.ai/auth/kaya-bridge/google",
          "https://www.yunhou.ai/auth/kaya-bridge/google"
        ]
      }
    }
  }
}
```

---

## 4. Website 与 BFF 改造指南（`yunhou-website`）

### 4.1 Web 登录两跳时序

```text
浏览器 (SPA)              Website BFF              yunhou-users (api.yunhou.ai)         Google
   │                          │                               │                            │
   │ 点击 "Continue with Google"                              │                            │
   │ ────────────────────────────────────────────────────────▶│ GET /auth/google/redirect  │
   │                          │                               │   ?app_id=intl-website     │
   │                          │                               │   &redirect_uri=.../auth/callback/google
   │◀─────────────── 302 accounts.google.com/o/oauth2/v2/auth ─────────────────────────────│
   │                                                                                       │
   │ 用户完成授权 ────────────────────────────────────────────────────────────────────────▶│
   │◀─────────────── 302 https://yunhou.ai/auth/callback/google?code=...&state=... ────────│
   │                                                                                       │
   │ [第 1 跳] SPA 识别路径 /auth/callback/google             │                            │
   │ ────────────── window.location.replace ─────────────────▶│ GET /auth/google/callback  │
   │                          │                               │   ?code=...&state=...&app_id=intl-website
   │                          │                               │ 换 token + 拉 userinfo ───▶│
   │◀── 302 https://yunhou.ai/auth/callback/google#token=...&refresh_token=... ────────────│
   │                          │                               │                            │
   │ [第 2 跳] SPA 解析 hash  │                               │                            │
   │ ── POST /auth/session ──▶│ 签发 HttpOnly Cookie          │                            │
   │ ── GET /auth/me ────────▶│ (后续代理转发 /api/*)         │                            │
```

### 4.2 BFF 侧（`server/src/index.ts`）

- **`POST /auth/session`、`GET /auth/me`、`POST /auth/logout` 及 `/api/*` 代理均无需任何代码改动**：BFF 只处理 Yunhou 签发的 `{access_token, refresh_token}` 与签名 HttpOnly Cookie，完全与上游 OAuth provider 解耦。
- **Vite 本地开发代理（`vite.config.ts`）**：确认 `/auth/callback/google` 与 `/auth/kaya-bridge/google` **不要**加入 `server.proxy` 转发到 `:3001`，让 Vite 直接回落到 SPA `index.html`。

### 4.3 Website SPA 逐文件改造清单

1. **站点区域配置**（`src/site/config/types.ts`、`src/site/config/regions/intl.ts`、`cn.ts`）：
   - 将 `auth` 配置从单 `provider` 扩展为支持多登录方式（建议保留兼容字段或迁移为 `providers: ('google' | 'github' | 'wechat')[]`）：
     - `intlSiteConfig.auth.providers = ['google', 'github']`
     - `cnSiteConfig.auth.providers = ['wechat']`（**严禁包含 `'google'`**）
2. **Auth API & Context**（`src/api/auth.ts`、`src/context/AuthContext.tsx`）：
   - 扩展 `loginWithOAuth(provider: 'github' | 'google' | 'wechat')`：
     - `provider === 'google'` 时：`redirect_uri` 设为 `` `${window.location.origin}/auth/callback/google` ``；
     - `github` / `wechat` 保持 `` `${window.location.origin}/auth/callback` ``。
   - 新增 `buildGoogleCallbackUrl(code: string, state: string): string`：
     ```ts
     const url = new URL(`${siteConfig.auth.yunhouUsersUrl}/auth/google/callback`);
     url.searchParams.set('code', code);
     url.searchParams.set('state', state);
     url.searchParams.set('app_id', YUNHOU_APP_ID);
     return url.toString();
     ```
3. **路由注册**（`src/App.tsx`）：
   - 新增两条客户端路由（保留既有 `/auth/callback` 与 `/auth/kaya-bridge` 不变）：
     ```tsx
     <Route path="/auth/callback/google" element={<AuthCallbackPage providerOverride="google" />} />
     <Route path="/auth/kaya-bridge/google" element={<KayaBridgePage providerOverride="google" />} />
     ```
4. **Web 回调页**（`src/site/pages/AuthCallbackPage.tsx`）：
   - 接收可选 prop `providerOverride?: 'github' | 'google' | 'wechat'`（当位于 `/auth/callback/google` 时固定为 `'google'`）。
   - **第 1 跳**：检测到 `?code&state` 时，若 `provider === 'google'` 跳转到 `buildGoogleCallbackUrl(code, state)`；检测到 `?error&state` 时，剥除 `code` 并转发到 `${yunhouUsersUrl}/auth/${provider}/callback`（带 `app_id=YUNHOU_APP_ID`）。
   - **第 2 跳**：解析 `window.location.hash` 中的 `token` / `refresh_token` / `error` / `reason`——复用既有 `exchangeSession()` → `refresh()` → `navigate('/console')` 与 `/auth/login?error=...&reason=...`，保留 `processed.current` StrictMode 防双跑守卫。
5. **桌面端桥接页**（`src/site/pages/KayaBridgePage.tsx`）：
   - 接收可选 prop `providerOverride?: 'github' | 'google' | 'wechat'`。
   - 当 `providerOverride === 'google'` 时：
     - **第 1 跳（`?code&state` 或 `?error&state`）**：转发目标固定为 `${siteConfig.auth.yunhouUsersUrl}/auth/google/callback`，且 `app_id` **必须继续硬编码使用 `KAYA_BRIDGE_APP_ID_INTL`（`'intl-website'`）**，不得读 `VITE_YUNHOU_APP_ID`。
     - **第 2 跳（`#token` 或 `#error`）**：唤起 scheme 使用：
       - Prod（`yunhou.ai` / `www.yunhou.ai`）：`kaya-intl://auth/google-callback`
       - Staging（`window.location.hostname === 'staging.yunhou.ai'` 或 query `desktop_scheme=kaya-intl-dev`）：`kaya-intl-dev://auth/google-callback`
       - 原样拼接 `window.location.hash`；保留手动打开链接、`fallbackScheme` 与「只复制 `refresh_token`」兜底按钮，绝不读取 cookie、不写 `localStorage`、不上报任何埋点。
6. **登录/注册页 UI 与文案**（`AuthLoginPage.tsx`、`AuthRegisterPage.tsx`、`AuthShell.tsx`、i18n 文件）：
   - 在 `AuthShell.tsx` 新增 `GoogleIcon`。
   - 登录页与注册页按当前区域配置的 `providers` 列表渲染按钮（`intl` 同时显示 Google 与 GitHub，建议把 Google 放在主推荐位或并列展示；`cn` 只显示微信）。
   - 保留 `disabledHosts` / `useLoginGate` 与 `subscription_expired` 守卫逻辑不变。
   - 新增 i18n 文案键：
     - `auth.login.googleCta`（例如 `"Continue with Google"`）
     - `auth.register.googleCta`（例如 `"Sign up with Google"`）
     - `auth.error.google_upstream`（例如 `"Google sign-in failed due to an upstream error. Please try again."`）
     - 确认已有 `auth.error.access_denied` / `auth.error.auth_failed` 兜底文案。

---

## 5. Kaya 桌面客户端改造指南（`yunhou-terminal`）

### 5.1 桌面端 OAuth 时序

```text
Kaya Desktop (intl)         系统浏览器              yunhou-users (api*.yunhou.ai)      Google / Bridge 页
   │                            │                               │                            │
   │ 点击 "Continue with Google"│                               │                            │
   │ ── auth_start_google ─────▶│ GET /auth/google/redirect     │                            │
   │    (记录 pending_login_since)  ?app_id=intl-website        │                            │
   │                            │   &redirect_uri=.../auth/kaya-bridge/google                │
   │                            │──────────────────────────────▶│ 302 Google 授权页 ────────▶│
   │                            │                               │                            │
   │                            │ 用户在系统浏览器授权完成                                   │
   │                            │◀──────── 302 https://yunhou.ai/auth/kaya-bridge/google?code&state
   │                            │                               │                            │
   │                            │ [Bridge 第 1 跳] 转发 ───────▶│ GET /auth/google/callback  │
   │                            │                               │ 换 token + userinfo        │
   │                            │◀──────── 302 https://yunhou.ai/auth/kaya-bridge/google#token=...
   │                            │                               │                            │
   │                            │ [Bridge 第 2 跳] 唤起 OS scheme                            │
   │◀── kaya-intl://auth/google-callback#token=...&refresh_token=... ────────────────────────│
   │                            │                               │                            │
   │ 校验 deep-link + dedup + CSRF                              │                            │
   │ POST /auth/refresh ───────────────────────────────────────▶│ 轮转 refresh_token + 校验权益
   │◀── 权威 user + subscription ───────────────────────────────│                            │
   │ 写入 Keychain/Vault，UI 进入已登录                         │                            │
```

### 5.2 Rust / Tauri 侧逐文件改造清单

1. **Deep-Link 校验器**（`src-tauri/src/auth_deep_link.rs`）：
   - `tauri.intl.conf.json` / `tauri.intl.dev.conf.json` 已声明 scheme `kaya-intl` / `kaya-intl-dev`，**无需改 Tauri bundle 配置**。
   - 新增 `is_google_callback_url`（完全复用 `is_github_callback_url` 的安全校验规则）：
     ```rust
     /// 只处理 `kaya-intl://auth/google-callback`（intl-prod）和
     /// `kaya-intl-dev://auth/google-callback`（intl-staging）。
     pub fn is_google_callback_url(url: &url::Url) -> bool {
         matches!(url.scheme(), "kaya-intl" | "kaya-intl-dev")
             && url.host_str().is_some_and(|h| h.eq_ignore_ascii_case("auth"))
             && url.path() == "/google-callback"
             && url.port().is_none()
             && url.username().is_empty()
             && url.password().is_none()
     }
     ```
2. **发起 Google 登录命令**（`src-tauri/src/auth_tauri.rs` + `src-tauri/src/lib.rs`）：
   - 新增桥接地址与授权 URL 构造（复用 `AuthStartWechatArgs { staging }`）：
     - `kaya_bridge_google_url(staging: bool)` → `format!("{}/auth/kaya-bridge/google", website_base(Region::Intl, staging))`
     - `build_google_redirect_url(staging: bool)` →
       `format!("{}/auth/google/redirect?app_id=intl-website&redirect_uri={}&desktop_scheme={}", users_base(Region::Intl, staging), urlencoding::encode(&kaya_bridge_google_url(staging)), desktop_scheme(Region::Intl, staging))`
   - 新增 `#[tauri::command] pub async fn auth_start_google<R: Runtime>(app, state, args)`：
     - **必须保留区域守卫**：`if state.region() != Region::Intl { return Err("auth_start_google is intl-only (region mismatch)".to_string()); }`
     - 设置 `*state.pending_login_since.lock() = Some(std::time::Instant::now())`；若 `app.opener().open_url(...)` 失败需回滚 `pending_login_since` 与 `staging`。
   - 在 `src-tauri/src/lib.rs` 的 `tauri::generate_handler![...]` 中注册 `auth_tauri::auth_start_google`。
3. **Deep-Link 接收与单实例转发**（`src-tauri/src/auth_tauri.rs`）：
   - `handle_deep_link_url`：
     - 新增 `let is_google = is_google_callback_url(&url);`
     - 放行判定改为 `if !is_wechat && !is_github && !is_google { return; }`
     - 区域交叉守卫改为 `if (is_wechat && region != Region::Cn) || ((is_github || is_google) && region != Region::Intl)`
     - 下游的 60 秒内存 dedup、CSRF `pending_login_since` 校验、7 天指纹持久化 dedup、`parse_oauth_fragment`、`/auth/refresh` 轮转与 Keychain 落盘**完全共用既有管线**。
   - `forward_argv_deep_links`（Windows / 二次拉起实例关键路径）：
     - 过滤条件补上 `|| is_google_callback_url(&url)`，否则 Windows 上浏览器唤起新进程转发 `argv` 时会静默丢弃 Google 回调。
4. **修复 `EntitlementSnapshot.provider` 硬编码问题（重要）**：
   - 现状（`auth_tauri.rs:644` & `auth_region.rs:179`）：`map_refresh_data_to_snapshot(&env.data, oauth_provider(region))` 目前对 `Region::Intl` 一律写死 `"github"`（因为 `/auth/refresh` 响应体不带 `provider` 字段）。
   - 建议改造：
     - 在 `handle_deep_link_url` 识别出 `is_google` / `is_github` 时，记录当前登录方式（`"google"` vs `"github"`）并持久化到认证状态（或启动刷新时调用一次 `GET /user/identities` 展示绑定身份），避免 Google 登录用户在「账户设置」里看到错误的 `"GitHub"` 标签。

### 5.3 桌面端前端 UI 改造清单（`src/`）

1. `src/lib/tauri.ts`：新增 `authStartGoogle()`，调用 `invoke("auth_start_google", { args: { staging: STAGING } })`。
2. `src/lib/auth.ts`：在 `useAuth` store 中新增 `startGoogle`。
3. 国际版登录入口组件（`src/components/ChatAuthGate.tsx`、`src/components/AccountChip.tsx`、`src/components/SettingsAccount.tsx`）：
   - 当 `REGION === "intl"` 时，同时展示 **Google 登录**（调用 `authStartGoogle()`）与 **GitHub 登录**（调用 `authStartGithub()`）；
   - 当 `REGION === "cn"` 时，保持仅展示微信登录，严禁出现 Google 入口。
4. 错误提示：确保 Deep-Link 收到 `error=auth_failed&description=google_upstream`（来自 `reason=google_upstream`）或 `error=access_denied` 时，Toast 展示清晰的可重试提示。
5. **安全不变量（切勿破坏）**：
   - 所有 deep-link 日志必须继续走 `redact_deep_link_for_log(&url)`，**绝不打印 fragment token 原文**。
   - 不可信输入规则不变：fragment 中的 `has_access` / `user_id` 一律忽略，必须经 `POST /auth/refresh` 校验并取得权威状态后才视为登录成功。
   - 桥接页「手动粘贴登录令牌」兜底通道保持仅粘贴 `refresh_token` 即可通用（与 provider 无关）。

---

## 6. 部署与配置联动（`yunhou-deploy`）

1. **Seed 模板更新**：在 `seeds/intl.staging.json` 与 `seeds/intl.prod.json` 的 `intl-website.config.oauth_providers` 下补充 `"google"` 配置块（结构见 §3）。
2. **线上已有环境配置**：部署新版 `yunhou-users` 后，对 `intl-staging` 与 `intl-prod` 的 `intl-website` 执行 `PATCH /admin/apps/intl-website` 写入真实 `client_id`、`client_secret` 与对应的 `callback_urls`（`cn-staging` / `cn-prod` 不做操作）。
3. **Dashboard 路由覆盖清单**：在 `dashboard/config/endpoint-catalog.json` 中登记或忽略 `GET /auth/google/redirect` 与 `GET /auth/google/callback`，以通过 `yunhou-users` 的 `TestRouteInventory_CatalogCoverage` 漂移门禁。

---

## 7. 跨端联合验收清单

- [ ] **Web 端全新注册**：国际站点击 Google 登录 → Google 授权 → 落地 `/auth/callback/google` → 跳转 `/console`，DB 生成 `users` + `social_identities(provider='google')` + 7 天 `trial` 订阅，PostHog 收到 `signup_completed(auth_provider='google', region='intl')` 与 `trial_started(region='intl')`。
- [ ] **Web 端同邮箱合并**：先用邮箱 `a@gmail.com` 通过 GitHub 登录，再以同一已验证邮箱通过 Google 登录 → 命中同一 `user_id`，已有订阅与额度完整保留，不重复发试用、不重复发 `signup_completed`。
- [ ] **Web 端拒绝与异常兜底**：Google 授权页点取消 → 跳转 `/auth/login?error=access_denied...`；模拟上游错误 → 跳转 `/auth/login?error=auth_failed&reason=google_upstream`，展示友好提示且可再次重试。
- [ ] **桌面端登录与持久化（macOS & Windows）**：国际版 Kaya 点击 Google 登录 → 浏览器授权 → 经 `/auth/kaya-bridge/google` 唤起 `kaya-intl[-dev]://auth/google-callback#...` → `/auth/refresh` 成功，重启客户端保持登录；Windows 二次唤起单实例转发正常；手动粘贴 `refresh_token` 兜底通道可用；账户页显示正确的登录方式（Google）。
- [ ] **国内版隔离回归**：`cn` 网站与 `cn` Kaya 桌面端不渲染任何 Google 按钮；直接请求 `cn` 后端 `/auth/google/redirect?app_id=yunhou-website&...` 返回 `404`。
