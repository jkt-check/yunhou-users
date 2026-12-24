# PROJECT_CONTEXT.md — Yunhou Users 业务与架构规范

> 本文件由原仓库根目录 `CLAUDE.md` 100% 无损迁移而来，作为项目专属业务领域、OAuth/支付/计费/用量/模型网关边界与开发约定的权威参考（协同流程与 PR 门禁见根 `AGENTS.md`）。

This file provides guidance to kscc (claude.ai/code) when working with code in this repository.

## Project Overview

Yunhou Users is a **shared user management API** serving multiple consumer applications via RESTful APIs. All apps share the same user identity — one account per person across all consumers. Authentication is **GitHub OAuth, Google OAuth 2.0 / OIDC (intl-only), and WeChat Open Platform 网站应用 (QR-code) login** (via `/auth/github/*`, `/auth/google/*`, and `/auth/wechat/*` redirect flows); there is no email/password registration, no `POST /auth/login`. Google and WeChat mirror the GitHub flow — same JWT issuance, same BFF-facing fragment-based redirect contract. The `social_identities.provider` CHECK constraint already permits `'github'`, `'google'`, and `'wechat'`.

## Architecture

- **Shared identity**: One user account across all consumer apps
- **Plan-based access**: Apps are accessible only through an active subscription whose active Plan includes the requested app
- **API-first**: Consumer apps integrate via REST; no server-rendered UI
- **OAuth redirect flow**: Login is via `/auth/{github,google,wechat}/redirect` → `/auth/{github,google,wechat}/callback`. Yunhou holds each app's GitHub OAuth App `client_secret` / Google OAuth `client_secret` / WeChat Open Platform 网站应用 AppSecret and runs the code exchange server-side. There is no `POST /auth/login` endpoint. All three providers share `util.IssueOAuthState` for the HMAC state token — the state binding is `(appID, callbackIndex)`, provider-agnostic.
- **Subscription-derived authorization**: Login remains available without a usable subscription, but JWT `scope` and `subscription.has_access` are narrowed according to the subscription decision matrix below
- **Subscription expiry contract**: `subscriptions.expires_at` is set to a meaningful RFC3339 timestamp on activation — except the documented degraded branch where the plan row is missing at activation time, which writes NULL + audit log `subscription_expiry_plan_missing`. When neither the channel webhook payload nor the BFF's `/payments/orders/:id/confirm` input supplies `sub_expires_at` (WeChat v3 NATIVE never does), `service.resolveSubExpiry` falls back to `time.Now() + plan.interval_days*24h`. Pre-fix rows (activated before 2026-07-27) stay NULL — the auth path's `isExpiredAt` treats NULL as "never expires"; BFF UI should branch on `expires_at: null`, not on field absence. The `SubscriptionInfo.ExpiresAt` JSON field is always present (no `omitempty`).
- **Refresh token rotation**: Every refresh invalidates the old refresh token and issues a new one. Rotation records `revoked_at` + `rotated_to` on the old session (migration 020); a retry presenting the old token within the 60s grace window follows `rotated_to` and rotates the successor (lost-response retry on flaky networks), while a replay outside the window revokes the whole (user, app) session family

### Commercial plans

Plans are the commercial source of truth. In addition to identity, price, interval, app scope, and active state, each Plan carries `is_listed`, `accepting_new_subscriptions`, `currency`, `trial_days`, nullable `description`, `display_order`, and DB-managed `updated_at`. `currency` is restricted to `CNY` / `USD` / `EUR`, `trial_days` must be non-negative, and quote/order currency plus quote trial duration are derived from the Plan.

`is_listed` controls catalog presentation independently from `accepting_new_subscriptions`, which controls whether new subscriptions/orders may be created. Migration 014 retired the `free` Plan (`is_active=false`, `accepting_new_subscriptions=false`), dropped the `is_default` column, and removed the default-plan fallback. Admin create/patch reject any legacy `is_default` input with 400. Migration 016 re-prices `monthly` (¥19.9/mo) and `yearly` (¥199.9/yr) to match the yunhou-website frontend promo, and fully retires `quarterly` (`is_listed=false`, `is_active=false`) and hides `free` from the public catalog (`is_listed=false`). The public `GET /apps/:id/plans` therefore returns exactly `monthly` + `yearly`. Migration 018 seeds the `trial` Plan (active, `is_listed=false`, `accepting_new_subscriptions=false`, `trial_days=7`, apps = full-feature set) — it is NOT purchasable and never appears in the catalog; `AuthService.grantTrialSubscription` best-effort grants a 7-day subscription to every user at first login, so "no subscription" is a rare state in practice.

### Layering

`model` (structs) → `repo` (SQL, `*sqlx.DB`) → `service` (business logic) → `handler` (HTTP I/O) → `router` (wiring)

All repos are interface-based (`repo.UserRepo`, etc.) for testability. Handler tests use hand-rolled mock structs with function fields — no external mocking libraries.

### Auth Flow

1. `GET /auth/{github,google,wechat}/redirect` → `GET /auth/{github,google,wechat}/callback` — the GitHub OAuth / Google OAuth 2.0 (intl-only) / WeChat Open Platform 网站应用 redirect flows. Yunhou holds each app's `client_secret` (GitHub/Google) / `app_secret` (WeChat) and runs the code exchange server-side. The callback redirects to the BFF with the JWT in the URL fragment. Google populates `email` (for email-merge) only when `email_verified=true`; WeChat additionally requires `unionid` from `/sns/userinfo` (rejected with `reason=wechat_no_unionid`).
2. `POST /auth/refresh` — exchanges refresh token for new tokens (checks subscription, rotates refresh token)
3. `POST /auth/logout` — revokes refresh token
4. Consumer apps verify access tokens locally via `GET /.well-known/jwks.json` (RSA256 JWK, kid=`yunhou-users-rsa`)

**Plan-based access decision matrix**:

| Subscription state | JWT `scope` | `subscription.plan_id` | `subscription.has_access` |
|---|---|---|---|
| No subscription | `[]` | Empty / null-equivalent | `false` |
| Expired subscription | `[]` | Historical Plan ID preserved | `false` |
| Active subscription, active Plan | `plan.apps` | Current Plan ID | `true` only when `plan.apps` contains the requested `app_id`; otherwise `false` |
| Active subscription, inactive Plan | `[]` | Current Plan ID preserved | `false` |

`subscription.is_accepting_new` is always present. It is `true` only when the selected/historical Plan is active and has `accepting_new_subscriptions=true`; it does not itself grant access.

### JWT Claims

| Claim | Type | Description |
|---|---|---|
| `sub` | string | User UUID |
| `iss` | string | Issuer; server-validated as `"yunhou-users"` |
| `aud` | string array | App IDs the token is valid for; server-validated to include the requested `app_id` |
| `app_id` | string | App ID the token was issued for (matches `aud[0]`) |
| `scope` | string array | Apps from the user's active Plan; empty for no subscription, expired subscriptions, or inactive Plans |
| `exp` | int (Unix s) | Expiry — set to `iat + JWT_ACCESS_TTL` |
| `iat` | int (Unix s) | Issued-at |

## Development Commands

- `make build` — compile to `bin/server`
- `make run` — run dev server (default :8080)
- `make test` — run unit tests with race detection and coverage (`./internal/...`)
- `make e2e` — run E2E tests against local PostgreSQL (`./tests/e2e/`)
- `make lint` — run `go vet`
- `make deps` — tidy go.mod
- `make generate-keys` — generate RSA key pair in `keys/`
- `go test -race -run TestFoo ./internal/service/` — run a single test
- Database migration: apply `001_init.sql` through `021_usage_events.sql` in numeric order (each depends on the prior; running out of order fails). Migration 012 adds the commercial Plan fields and the `plan_change_log` audit table; migration 013 relaxes the audit-log FK to `ON DELETE SET NULL`; migration 014 retires `free` and drops `is_default` + `plans_one_default`; migration 015 makes `plan_change_log.before`/`after` nullable so CreatePlan (`before=NULL`) and DeletePlan (`after=NULL`) can write audit rows per spec §6.1; migration 016 re-prices `monthly`/`yearly` to ¥19.9/¥199.9 and retires `quarterly` + hides `free` from the public catalog (see `docs/superpowers/specs/2026-07-25-plan-pricing-realignment-design.md`); migration 017 is a deliberate no-op marker documenting the `subscriptions.expires_at` no-backfill decision (see `migrations/017_sub_expiry_does_not_backfill.sql`); migration 018 seeds the `trial` plan (active, not purchasable, not listed, `trial_days=7`) backing `AuthService.grantTrialSubscription` — every new user gets a best-effort 7-day trial subscription at first login (`internal/service/auth.go`); migration 019 appends `yunhou-website` to full-feature plans' `apps[]` and the kaya bridge URLs to its wechat `callback_urls` (kaya desktop login); migration 020 adds `sessions.revoked_at` + `sessions.rotated_to` backing the 60s refresh-rotation grace window (lost-response retry vs. replay disambiguation in `AuthService.RefreshToken`); migration 021 adds the `usage_events` heartbeat table (`(user_id, client_event_id)` idempotency key) backing `POST /user/usage/heartbeat` and the `/admin/stats/*` reads — apply 021 with (or before) the binary that registers those routes, since heartbeat writes against a pre-021 schema fail with 500. **Migration 020 must be applied BEFORE deploying the binary that references it** — every revoke/rotate path now writes `revoked_at`, so the new code against a pre-020 schema turns every refresh/logout/code-exchange into a 500. The reverse order (old binary, new schema) is safe: old rotations just leave `rotated_to` NULL and retries degrade to the pre-020 family-revoke behavior. Note the behavior change 020 enables: presenting ANY revoked refresh token (e.g. a client retrying after logout) is now a reuse verdict that revokes the whole (user, app) family, whereas pre-020 it was a silent 401 at lookup. Migrations 008 (removes `lemonsqueezy`) and the Phase-2 014+015 default-plan removal must deploy with the corresponding code that no longer references `is_default` / `FindDefault` / default-plan fallback. After applying 007, run the server once so `BackfillAppSecrets` populates `secret_hash` for pre-existing app rows; capture the plaintexts from the deploy log and rotate them via `POST /admin/apps/:id/rotate-secret`.

## Required Environment Variables

| Variable | Required | Default | Notes |
|---|---|---|---|
| `PORT` | No | `8080` | |
| `DATABASE_URL` | No | `postgres://localhost/yunhou_users?sslmode=disable` | |
| `RSA_PRIVATE_KEY_PATH` | No | `keys/private.pem` | File path |
| `RSA_PUBLIC_KEY_PATH` | No | `keys/public.pem` | File path |
| `JWT_ACCESS_TTL` | No | `15m` | Must be positive |
| `JWT_REFRESH_TTL` | No | `168h` (7 days) | Must be > access TTL; ≤ 365 days |
| `ORDER_EXPIRY_DURATION` | No | `30m` | Pending order TTL; sweeper flips to `expired` after this |
| `SWEEPER_INTERVAL` | No | `1m` | Must be strictly < `ORDER_EXPIRY_DURATION` |
| `USAGE_TOKEN_BUCKET_SIZE` | No | `hour` | kaya token 用量统计的部署级桶粒度：`hour` \| `day`（usage-stats.md v1.2，migration 047）。摄入不匹配即 `bucket_size_mismatch`；所有读查询固定过滤该值（防双计）。hour↔day 切换必须先跑一次性清桶/迁移 runbook |
| `USAGE_TOKEN_RETENTION_DAYS` | No | `180` | `usage_token_buckets` 云端保留天数（必须为正）；进程内 sweeper 每日删除更早的桶与墓碑，与客户端本地 180 天滚动窗口对齐 |
| `USAGE_TOKEN_EXPORT_MAX_ROWS` | No | `500000` | 导出单次行数上限（契约 §4.6 的 `EXPORT_MAX_ROWS`，必须为正）。超限默认 400 `export_too_large`（fail-closed，绝不静默截断）；`allow_truncated=true` 才返回前 N 行并带 `X-Result-Truncated/Returned/Limit` 头 |
| `STRIPE_WEBHOOK_SECRET` | No | (empty) | Empty = Stripe webhooks return 404 |
| `WECHAT_PAY_API_V3_KEY` | Required when enabling real-mode WeChat Pay | (empty) | Exactly 32 bytes in real mode; part of the six-field all-or-none tuple below. All six may be empty when real WeChat Pay is disabled. |
| `WECHAT_PAY_MCH_ID` | Required when enabling real-mode WeChat Pay | (empty) | 微信支付商户号; part of the six-field all-or-none tuple enforced by `Config.Validate`. |
| `WECHAT_PAY_APP_ID` | Required when enabling real-mode WeChat Pay | (empty) | WeChat Open Platform 网站应用 appid, written into the v3 NATIVE `UnifiedOrder` request body as `appid`. Part of the six-field tuple. |
| `WECHAT_PAY_NOTIFY_URL` | Required when enabling real-mode WeChat Pay | (empty) | Public callback URL passed to `UnifiedOrder` so WeChat knows where to POST async notifications. Part of the six-field tuple. |
| `WECHAT_PAY_MCH_PRIVATE_KEY_PATH` | Required when enabling real-mode WeChat Pay | (empty) | PEM path for the merchant's RSA private key (PKCS#1 or PKCS#8); signs every outbound `UnifiedOrder`. Part of the six-field tuple. |
| `WECHAT_PAY_MCH_CERT_PATH` | Required when enabling real-mode WeChat Pay | (empty) | PEM path for the merchant's X.509 certificate; serial (UPPERCASE HEX) goes into the outbound `Authorization` `serial_no`. Part of the six-field tuple. |
| `WECHAT_PAY_MOCK` | No | (empty) | `1` enables mock WeChat Pay; mock mode may leave the six real-mode fields empty or partially populated. Never enable in production. |
| `WECHAT_OAUTH_MOCK` | No | (empty) | `1` short-circuits WeChat OAuth upstream calls for development/testing. Never enable in production. |
| `ALIPAY_PUBLIC_KEY_PATH` | No | (empty) | PEM path; empty = Alipay webhooks return 404 |
| `PAYPAL_ENV` | No | (空=禁用) | `sandbox` \| `live`; selects which webhook_id/API base is active. 空值=未启用（渠道返回 404），仅在真正启用 PayPal 时设值 |
| `PAYPAL_WEBHOOK_ID_SANDBOX` | No | (empty) | PayPal sandbox webhook ID; empty = sandbox disabled |
| `PAYPAL_WEBHOOK_ID_LIVE` | No | (empty) | PayPal live webhook ID; empty = live disabled |
| `PAYPAL_API_BASE_SANDBOX` | No | `https://api-m.sandbox.paypal.com` | |
| `PAYPAL_API_BASE_LIVE` | No | `https://api-m.paypal.com` | |
| `GITHUB_CLIENT_ID` / `GITHUB_CLIENT_SECRET` | No | (empty) | Not consumed by the running redirect flow — `/auth/github/*` reads each app's GitHub OAuth App credentials from `apps.config.oauth_providers.github` in the DB. Safe to leave blank. |
| `OAUTH_STATE_SECRET` | Yes | (required) | HMAC key for the OAuth `state` parameter (`/auth/{github,google,wechat}/redirect` + `/auth/{github,google,wechat}/callback`). The state binding is provider-agnostic — all flows share `util.IssueOAuthState` and bind `(app_id, callback_index)`. Server-side only — multi-instance deployments must share the same value. **Minimum 32 characters** — `Config.Validate` rejects shorter values. Generate with `openssl rand -hex 32`. |
| `PAYPAL_L3_E2E_MODE` | No | (empty) | Dev-only gate for `POST /test/login?plan_id=<plan-id>`. `1` enables the endpoint; any other value (or unset) makes the handler return 404. Every enabled request must supply an explicit Plan ID. Used by `tests/e2e-ui/` to mint JWTs without OAuth. |
| `INFERENCE_ACCOUNT_RPM` | No | `120` | Global per-billing-account requests-per-minute limit, enforced in the business admission together with the selected policy's `rpm_limit` and the customer Key's `rpm_limit` (all three are simultaneous hard limits). Counted in PostgreSQL (rolling 60s window) so all instances/Keys and both `/chat` and `/v1` share one account counter. `0` disables the account-level limit. |
| `DEEPSEEK_API_KEY` | No (empty = chat disabled) | (empty) | Server-side DeepSeek API key backing `POST /chat`. Empty = endpoint returns 404 (same convention as empty webhook secrets). Consumer apps never see it — they call `/chat` with a user JWT. |
| `DEEPSEEK_BASE_URL` | No | `https://api.deepseek.com` | OpenAI-compatible API origin; ChatService appends `/chat/completions`. |
| `DEEPSEEK_MODEL` | No | `deepseek-v4-flash` | Model name sent in the upstream `chat.completions` body. |
| `CHAT_LOG_PATH` | No | (empty) | Chat access audit log file: one JSON line per request (`user_id`, `app_id`, `session_id`, input messages, parsed output text, status, duration). Empty = disabled (endpoint still works, no audit trail). File is opened 0o600 (conversation content is PII). Server fails to start if the path is set but unopenable. |

## API Response Format

JSON business endpoints generally return:
```json
{"code": <int>, "data": <object|null>, "message": <string|null>}
```

- `code`: 0 on success, HTTP status code on error
- `data`: response payload on success, null on error
- `message`: null on success, error description on error

Exceptions: `GET /.well-known/jwks.json` returns a raw JWKS object, while successful OAuth redirect/callback endpoints return HTTP 302 redirects rather than JSON. The `/v1/*` standard-protocol surface is also an exception: it renders **each protocol's native shapes** (OpenAI `{"error":{"message","type","code"}}`, Anthropic `{"type":"error","error":{"type","message"}}`) and never the management envelope — including the rejections of the generic middleware (the per-IP abuse guard answers with the protocol-native shape, not `{code,data,message}`).

## Endpoints

**Business rate limits (RPM/TPM) are enforced in the business admission, not in the
auth middleware** (Task 4). The global account RPM (`INFERENCE_ACCOUNT_RPM`), the
selected entitlement policy's `rpm_limit` and the customer Key's `rpm_limit` are three
simultaneous hard limits; the policy `tpm_limit` is an account-level token limit
(rolling 60s settled tokens + all in-flight reservations). The counting is persistent in
PostgreSQL (`inference_rate_reservations`), so every instance, every Key and both
`/chat` and `/v1` share one account counter; switching plans never resets the minute.
A rate rejection is HTTP 429 `rate_limited` — strictly separate from the monetary
`quota_exceeded`, so money/PAYG can never buy past RPM/TPM. A storage outage fails
closed with HTTP 503 `service_unavailable` (never a fake quota exhaustion).

**Public** (rate-limited 10/s burst 20 per IP):
- `GET /.well-known/jwks.json`, `POST /auth/refresh`, `POST /auth/logout`
- `GET /apps/:id/plans` — returns active and listed Plans (`is_active=true AND is_listed=true`) as `PublicPlan` DTOs, including `currency`, `trial_days`, nullable `description`, and `display_order` alongside price/app/provider/cycle data.
- `GET /auth/github/redirect` and `GET /auth/github/callback` — the GitHub OAuth Authorization Code flow. Yunhou holds the OAuth App's `client_secret` and runs the code exchange server-side; the BFF supplies Yunhou `app_id` and a whitelisted `redirect_uri`; Yunhou loads the OAuth credentials from the app configuration. See "Boundary" below.
- `GET /auth/google/redirect` and `GET /auth/google/callback` — the Google OAuth 2.0 / OIDC Authorization Code flow (**intl deployment only**; `cn` apps leave `apps.config.oauth_providers.google` unconfigured and receive 404). Yunhou holds each app's `client_secret` in `apps.config.oauth_providers.google` and exchanges the code at `oauth2.googleapis.com/token` + fetches `openidconnect.googleapis.com/v1/userinfo`. Upstream errors redirect to the BFF with `#error=auth_failed&reason=google_upstream`.
- `GET /auth/wechat/redirect` and `GET /auth/wechat/callback` — the WeChat Open Platform 网站应用 (QR-code) OAuth2.0 flow. Same posture as GitHub: Yunhou holds each app's `app_secret` and runs the code exchange server-side. The authorize URL is `open.weixin.qq.com/connect/qrconnect` (with mandatory `#wechat_redirect` fragment), and `redirect_uri` must match an entry in `apps.config.oauth_providers.wechat.callback_urls`. Yunhou REJECTS logins where `/sns/userinfo` lacks `unionid` (returned as `#error=auth_failed&reason=wechat_no_unionid`).
- `POST /test/login?plan_id=<plan-id>` — **dev-only** (gated by `PAYPAL_L3_E2E_MODE=1`, otherwise returns 404). `plan_id` is required; missing returns 400, unknown returns 404, inactive Plans return 400, while non-accepting Plans return 409 with `plan is not accepting new subscriptions`. Used by `tests/e2e-ui/` and `tests/integration/` to mint JWTs without going through OAuth. Never exposed in production.

**Health probe** (NOT rate-limited — registered before the public limiter in `router.Setup`):
- `GET /healthz` — DB-backed liveness/readiness. Returns 200 `{"code":0,"data":{"status":"ok"}}` or 503 `{"code":503,"message":"db unavailable"}` if the DB ping fails.

**User** (JWT Bearer auth, no explicit rate limit on `/user/*` except the heartbeat and the kaya token-usage surface):
- `GET /user/profile`, `PATCH /user/profile`, `GET /user/identities`, `DELETE /user/identities/:id`, `GET /user/subscriptions`, `POST /user/subscriptions`, `DELETE /user/subscriptions/:id`
- `POST /user/usage/heartbeat` — usage-analytics heartbeat intake (design: `2026-09-04-usage-analytics-design.md` in the yunhou-terminal repo). Body `{"beats":[{client_event_id, occurred_at, local_date, active_seconds, platform, app_version}]}`, 1–100 beats per request; identity (`user_id`/`app_id`) comes from the JWT, never the body. Per-USER rate limit (30/min sustained, burst 10 — keyed on the JWT subject, unlike the per-IP buckets elsewhere). Field bounds: `client_event_id` must be a UUID (idempotency key — duplicates are swallowed by the `(user_id, client_event_id)` unique constraint, response `data.inserted` reports rows actually written), `active_seconds` 0–3600, `platform` ∈ macos/windows/linux, `app_version` ≤64 chars. The payload is deliberately PII-free (no nickname/email/conversation content).
- kaya token 用量统计（contract: `docs/api/usage-stats.md` v1.2 in the yunhou-terminal repo; migration 047; handler `internal/handler/usage_tokens.go`）— kaya 客户端本地聚合的小时/天桶上传与用户自助查询。端点：`POST /user/usage/tokens/batch`（per-user 2/s burst 20）、`POST /user/usage/tokens/backfill`（~10/min burst 2）、`GET /user/usage/tokens/summary|breakdown|timeseries` 与 `GET /user/devices`（per-user 20/s burst 100——看板 10 个页面同时刷不 429；这四条路由挂在限流器之后的进程内响应缓存上：5 秒桶内同一用户 + 同一路由 + 同一组查询参数的请求共享结果，并发 miss 合并成一次下游执行，只缓存 200 JSON 响应；缓存命中同样消耗限流令牌）、`GET /user/usage/tokens/coverage`（独立 per-user 1/s burst 30 桶，不缓存——配置发现不该被看板流量挤掉）、`GET /user/usage/tokens/export`（~5/min burst 2；csv 直出文件流带公式注入防护，json 走 envelope 且 data 带 items/truncated/returned/limit；行数上限 `USAGE_TOKEN_EXPORT_MAX_ROWS`，超限默认 400 `export_too_large` fail-closed，`allow_truncated=true` 显式截断并带三个 `X-Result-*` 响应头）、`DELETE /user/usage/tokens`（~6/min burst 3——窗口删除每次写墓碑，不限流则墓碑无界增长，PR #61 review M6；无参=全量+用户级水位；`device_id`=设备级水位；`from/to`=窗口墓碑）、`POST /user/devices`、`GET /user/devices`、`PATCH /user/devices/:id`（只允许改 label）、`DELETE /user/devices/:id?purge=true`（撤销；purge 同时删该设备桶）（三条设备写 per-user ~10/min burst 5；`GET /user/devices` 是看板读路由，限流 20/s burst 100 见上）。摄入全或无（校验顺序即契约 §3.2；任一桶非法整批 400 零写入）、ON CONFLICT 覆盖不累加（客户端发累计值）、删除水位/墓碑使命中桶在重传时被 discarded 而非复活。写入成功（batch/backfill 上传、Usage 删除、设备注册/改名/撤销）会让该用户的查询缓存代次 +1，之后的看板查询不再命中写之前的旧条目（失败请求不失效）；缓存只在单进程内生效，多实例之间的新鲜度由 5 秒 TTL 兜底。错误按契约 §8：`{"code":<http>,"error":"<符号名>","message":...,"data":null|{"index":n},"request_id":"req_<uuid>"}`。本表组是本仓第四套用量表（前三套：021 心跳、022 /chat 计量、026 起 inference 计费计量），是客户端自报数据，不是计费依据。
- `POST /apps/:id/quote` — JWT-authed quote endpoint mounted at the engine level (NOT under `/user`) so the URL stays `/apps/:id/quote`; the handler reads `user_id` from JWT context but does NOT gate on subscription status — any authenticated user may quote any plan. `currency` and `cycle_config.trial_days` are derived from the Plan.
- `POST /chat` — JWT-authed chat proxy for consumer apps (kaya). Body `{"session_id":"<optional, ≤64 chars>","messages":[{"role":"system|user|assistant|tool","content":"..."}]}` (1–20 messages, ≤4 MiB each (system messages get their own ≤32768 budget), ≤4 MiB total — `len()` bytes, not runes; 400 otherwise). Optional `tools` (OpenAI tool schemas, ≤16 entries / ≤32 KiB total) and `thinking_enabled` are relayed verbatim upstream. Subscription-gated with the same decision matrix as token issuance: active subscription, not expired, active Plan whose `apps[]` contains the JWT `app_id` (403 otherwise). The server holds the `DEEPSEEK_API_KEY` and relays to `{DEEPSEEK_BASE_URL}/chat/completions` with `stream:true`, returning the upstream SSE verbatim (`text/event-stream`, flushed per chunk, `X-Accel-Buffering: no`). Upstream 429 → 429; other non-200 → 502; `DEEPSEEK_API_KEY` empty → 404. Exempt from the 20s `timeoutMiddleware` (skip list in `cmd/server/main.go`); the subscription gate's DB reads are bounded by `chatAccessTimeout` (10s) and the stream by `chatUpstreamTimeout` (5m) inside `ChatService`, plus a 6m per-response write deadline. When `CHAT_LOG_PATH` is set, every request (success AND failure) appends one JSON line to that file — `user_id`, `app_id`, `session_id`, input `messages` (per-message 1 KiB cap on error lines, `input_truncated`), parsed `output` text (SSE deltas concatenated; raw payload fallback; capped 64 KiB), `status` (`ok` / `error` / `disconnected` / `upstream_error`), `error`, `input_bytes`/`output_bytes` (real pre-truncation lengths) + duration; the raw SSE capture is capped at 256 KiB. Behind nginx, `/chat` needs `proxy_buffering off` + a long `proxy_read_timeout` (see `deploy/nginx.conf`).

**Payments & Refunds** (JWT Bearer auth, rate-limited 30/s burst 60 per IP):
- `POST /payments/orders`, `GET /payments/orders/:id`, `DELETE /payments/orders/:id`, `POST /payments/orders/:order_id/confirm`
- `GET /payments`, `GET /payments/:id`, `GET /payments/:id/refunds`
- `POST /refunds`, `GET /refunds/:id`
- New orders snapshot `plan.price` and `plan.currency`; PayPal requires a USD Plan and WeChat Pay requires a CNY Plan (`ErrPlanCurrencyMismatch` otherwise). Most channel webhooks carry `sub_expires_at` (Stripe `metadata`, PayPal `custom_data` / `resource.billing_info.next_billing_time`, Alipay `passback_params`); yunhou-users trusts them verbatim. **WeChat v3 NATIVE does not carry `sub_expires_at`** — when absent from both the channel payload and the BFF's `/payments/orders/:id/confirm` input, the `resolveSubExpiry` helper falls back to `plan.interval_days` (`time.Now() + interval_days*24h`); missing plan → `NULL` + audit log `subscription_expiry_plan_missing`. PayPal renewal (`onPaypalRenewalSucceeded`) deliberately diverges: missing `next_billing_time` audit-logs `paypal_renewal_no_expiry_hint` and refuses to extend the sub.

**App management** (internal service auth via `X-App-ID` + `X-App-Secret` headers, rate-limited 30/s burst 60 per IP):
- `GET /apps`, `GET /apps/:id`, `GET /apps/:id/provider-token/:channel` (PayPal OAuth token cached in-process for `expires_in − 60s` — typically ~9h, never shorter than the safety margin; singleflight dedupe avoids N concurrent fetches per `client_id`)
- `GET /admin/plans`, `GET /admin/plans/:id`, `POST /admin/plans`, `PATCH /admin/plans/:id`, `DELETE /admin/plans/:id`; create/patch accept the commercial fields but reject any `is_default` input with 400
- `POST /admin/apps` (returns plaintext `secret` once — only bcrypt hash is persisted), `PATCH /admin/apps/:id`, `POST /admin/apps/:id/rotate-secret` (returns new plaintext, invalidates the old one immediately)
- `GET /admin/stats/active?date=YYYY-MM-DD&granularity=day|week|month&group_by=platform|app_version&tz=Asia/Shanghai` — active users over `usage_events.occurred_at` in `tz` (default `Asia/Shanghai`): day = DAU of `date` (default: today in `tz`), week = `[date-6, date]`, month = `[date-29, date]`; `group_by` optional (sums groups into `total`, so a user on two platforms counts twice in grouped mode)
- `GET /admin/stats/usage-duration?from=&to=&granularity=day|month&group_by=...&tz=Asia/Shanghai` — per-period `SUM(active_seconds)`, distinct users, and derived `per_user_seconds` (app-alive duration, not interaction-active), bucketed by `occurred_at` in `tz`; range capped at 366 days
- `GET /admin/stats/new-users?from=&to=&tz=Asia/Shanghai` — signups per day from `users.created_at` in `tz` (default `Asia/Shanghai`)

**Channel webhooks** (signature verification, NOT JWT; rate-limited 200/s burst 400 per IP — looser bucket because traffic is upstream-driven):
- `POST /webhooks/payment/:channel` — `:channel` is `stripe` / `wechat_pay` / `alipay` / `paypal` / `paddle`. Returns 404 when the corresponding webhook secret env var is empty. Unknown channels also return 404 (defence-in-depth — the CHECK constraint is the backstop).

## Design Principles

- Immutable data patterns where appropriate
- Input validation at system boundaries
- No hardcoded secrets — all from env vars
- Parameterized queries only — no string interpolation
- Tokens stored as SHA-256 hashes; app shared secrets (`apps.secret_hash`) stored as bcrypt hashes — bcrypt is slow on purpose to defend against DB leaks
- Server-side secrets (X-App-Secret, refresh tokens) are returned to the caller **exactly once** at create/rotate/login time; only hashes persist. Rotation invalidates the prior value immediately; the one exception is the 60s refresh-rotation grace window (`refreshRotationGraceWindow` in `internal/service/auth.go`), where a retry with the just-rotated-out token follows the session's `rotated_to` link and rotates the successor instead of being rejected — this absorbs lost-response retries from clients on flaky networks without weakening replay detection (replays outside the window still trigger a family revoke).

## GitHub OAuth Boundary

The design principle for user/identity/payment key information: **Yunhou holds it; the website (BFF / consumer app) only handles lightweight business logic and never sees the raw secrets.**

| Key information | Held by | Reachable by |
|---|---|---|
| GitHub OAuth App `client_id` | yunhou-users | Echoed in the upstream `/login/oauth/authorize` URL the BFF redirects to. Public by design (appears in OAuth redirects anyway). |
| GitHub OAuth App `client_secret` | yunhou-users only | **Never** sent to the BFF. Used only inside `/auth/github/callback` to exchange the auth code for an access token. |
| `callback_urls` whitelist | yunhou-users | Compared against the BFF-supplied `redirect_uri` on every callback. Stored as plaintext array in `apps.config.oauth_providers.github.callback_urls` because Yunhou needs the values to construct the upstream URL. Multiple entries allowed (web/iOS/Android sharing one GitHub OAuth App). |
| GitHub `access_token` (after code exchange) | yunhou-users (transient) | Used exactly twice — `/user` then `/user/emails` — then dropped. Never written to DB. Never returned to the BFF. |
| `state` token (CSRF + open-redirect defence) | yunhou-users | HMAC-signed (`OAUTH_STATE_SECRET`); stateless — multi-instance deployment shares the secret. Binds `(app_id, callback_index)`. Expiry 5 min. |
| yunhou's own JWT | yunhou-users | Returned to the BFF via the redirect URL's **fragment** (`#token=...`) — fragment is not sent to servers, so the access_token doesn't leak via referer / logs. |

The legacy `POST /auth/login` direct-token path has been **removed entirely** — GitHub, Google (intl), and WeChat are the only login providers, all via the redirect flow described above.

## WeChat OAuth Boundary

The same boundary applies to WeChat Open Platform 网站应用 (website app) login. The flow uses `open.weixin.qq.com/connect/qrconnect` for the user-facing QR-code login, then exchanges the auth code at `api.weixin.qq.com/sns/oauth2/access_token` and fetches the user profile at `api.weixin.qq.com/sns/userinfo`.

| Key information | Held by | Reachable by |
|---|---|---|
| WeChat Open Platform 网站应用 AppID | yunhou-users | Echoed in the upstream `open.weixin.qq.com/connect/qrconnect` URL. Public by design. |
| WeChat Open Platform 网站应用 AppSecret | yunhou-users only | **Never** sent to the BFF. Used only inside `/auth/wechat/callback` to exchange the auth code for an access token. |
| `callback_urls` whitelist | yunhou-users | Compared against the BFF-supplied `redirect_uri` on every callback. Stored as plaintext array in `apps.config.oauth_providers.wechat.callback_urls`. |
| WeChat `access_token` (after code exchange) | yunhou-users (transient) | Used exactly once — `/sns/userinfo` — then dropped. Never written to DB. Never returned to the BFF. |
| WeChat `refresh_token` (after code exchange) | yunhou-users (transient) | Discarded. Yunhou has its own refresh-token model; the WeChat refresh_token has no use beyond refreshing the WeChat access_token, which Yunhou does not need post-login. |

**Identity key:** `social_identities.provider_uid = "wechat_" + unionid`. Yunhou REJECTS logins where `/sns/userinfo` does not return `unionid`. The 网站应用 flow requests only `scope=snsapi_login`; a missing `unionid` generally indicates that the website app is not bound under the same WeChat Open Platform account required for cross-app identity unification. This rejects per-app identity fragmentation — without unionid, the same WeChat user across two Yunhou consumer apps would get two Yunhou accounts.

**Cross-app unionid unification** requires all Yunhou consumer apps to register their WeChat 网站应用 under the SAME 微信开放平台 account. This is a Tencent-side requirement, not enforced in code; operators document it in the consumer-app onboarding runbook.

## Google OAuth Boundary

The same boundary applies to Google OAuth 2.0 / OIDC login (**international `intl` deployment only** — `cn` apps omit `apps.config.oauth_providers.google`). The flow authorizes at `accounts.google.com/o/oauth2/v2/auth` (`scope=openid email profile`, `prompt=select_account`), exchanges the code at `POST oauth2.googleapis.com/token`, and fetches the user profile at `GET openidconnect.googleapis.com/v1/userinfo`.

| Key information | Held by | Reachable by |
|---|---|---|
| Google OAuth `client_id` | yunhou-users | Echoed in the upstream `accounts.google.com/o/oauth2/v2/auth` URL. Public by design. |
| Google OAuth `client_secret` | yunhou-users only | **Never** sent to the BFF (masked as `"***"` on `/apps*` GETs). Used only inside `/auth/google/callback` to exchange the auth code. |
| `callback_urls` whitelist | yunhou-users | Compared against the BFF-supplied `redirect_uri` on redirect. Stored in `apps.config.oauth_providers.google.callback_urls`. |
| Google `access_token` (after code exchange) | yunhou-users (transient) | Used once for `GET /v1/userinfo`, then dropped. Never written to DB or returned to BFF. Google `refresh_token` / `id_token` are discarded. |
| `state` token | yunhou-users | Shared `util.IssueOAuthState` / `util.VerifyOAuthState` (`OAUTH_STATE_SECRET`), binding `(app_id, callback_index)` for 5 min. |

**Identity key & email-merge safety:** `social_identities.provider = "google"`, `provider_uid = "google_" + sub`. `Email` is populated **only** when `email_verified == true` so unverified accounts can never merge into an existing user's account. Upstream failures during code exchange or userinfo fetch redirect back to the BFF with `#error=auth_failed&reason=google_upstream`.

**PostHog `intl` analytics:** Brand-new users (`isNew == true`) signing up via `"google"` emit `signup_completed` (`region: "intl"`, `auth_provider: "google"`) and `trial_started` (`region: "intl"`), mirroring `"github"`. Email-merge logins (`isNew == false`) and `"wechat"` (`cn`) logins do not emit.
