# Yunhou Users API 接入文档

本文档面向内部应用开发者，介绍如何接入 Yunhou Users 共享用户管理系统。

## 概述

Yunhou Users 是一个共享用户管理 API，所有接入的应用共享同一套用户身份——每个用户只需一个账号即可使用所有接入应用。系统支持三种 OAuth 重定向登录：GitHub OAuth、Google OAuth 2.0（仅国际版）和 WeChat Open Platform 网站应用（扫码登录）。`POST /auth/login` 已下线，所有登录必须走下方对应的重定向流程。

核心概念：
- **Plan（订阅计划）**：定义商业属性与可访问的 App 列表。Plan ID 由运营侧自由定义（例：`monthly` / `quarterly` / `yearly`）
- **App（应用）**：接入的系统，如 yundian、yundash
- **Subscription（订阅）**：用户订阅某个 Plan

用户登录时，系统根据其订阅的 Plan 判断可以访问哪些 App。

---

## 快速接入

### 1. 配置 App

管理员在后台创建 App 后，应用获得 `app_id`（如 `yundian`）。

### 2. 用户登录

用户在你的应用中点击登录后：

1. 前端引导用户完成 GitHub、Google（国际版）或 WeChat OAuth 重定向流程。
2. 成功时 Yunhou 返回 HTTP 302，跳转到白名单中的 BFF `redirect_uri`，凭据位于 URL fragment：

```text
https://app.example.com/auth/callback#token=<access_token>&refresh_token=<refresh_token>&user_id=<uuid>&has_access=<bool>
```

3. 回调页用客户端 JavaScript 解析 fragment；fragment 不会发送到服务器。BFF 后续使用 JWT 调 API，并安全保存 refresh token 用于延长会话。

`has_access` 只在订阅有效、Plan 启用且 `plan.apps` 包含当前 `app_id` 时为 `true`。无订阅或订阅已过期时 `has_access=false` 且 JWT `scope=[]`。

> **首次登录自动发放 7 天试用**：新用户首次登录时，服务端会 best-effort 自动授予一条 `trial` Plan 的 7 天订阅（`AuthService.grantTrialSubscription`，migration 018）。因此"无订阅"状态在真实用户中很少出现；trial 属于全功能集合（含 `yunhou-website`/`yundash` 等 app），到期后按普通过期处理。trial 不可购买、不出现在目录中。

完整 JSON token 响应由 `POST /auth/refresh` 返回，示例见该接口章节。`POST /auth/logout` 仅撤销 refresh token，单独见登出章节。

**商业 Plan 新增错误**：

| Service sentinel | HTTP | 触发条件 |
|---|---|---|
| `ErrPlanNotAcceptingNew` | 409 | 创建订阅或订单时，Plan 不接受新订阅 |
| `ErrPlanCurrencyMismatch` | 400 | 下单渠道要求的币种与 `plan.currency` 不一致 |
| `ErrInvalidAppID` | 400 | 管理端创建/更新 Plan 时，`apps` 含未知或已停用的 App ID |

### 3. 调用用户信息接口

使用 `access_token` 调用用户接口：

```bash
curl https://your-yunhou-domain/user/profile \
  -H "Authorization: Bearer eyJhbGciOiJSUzI1NiIs..."
```

---

## 认证流程

### 登录时序图

```
用户          你的应用           Yunhou Users         GitHub
 │              │                     │                    │
 │──点击登录→│                     │                    │
 │              │──GET /auth/github/redirect?app_id=...&redirect_uri=... ─→│
 │              │                     │── 302 to github.com/login/oauth/authorize?... ─→│
 │              │                     │←── consent ─────────│
 │              │←─302 /auth/github/callback?code=...&state=... ─────│
 │              │                     │── exchange code (server-side) ─→│
 │              │                     │←── user info ───────│
 │              │←─302 redirect_uri#token=...&refresh_token=...&user_id=... ─│
 │              │  (fragment 由 BFF 前端解析；不上行)         │
 │              │──后续用 JWT 调其它接口──→│
```

### Token 刷新时序图

```
 │              │──POST /auth/refresh →│
 │              │  {refresh_token}      │
 │              │                    │
 │              │←─新 JWT + refresh ─│ (旧token失效)
 │←──继续使用──│                    │
```

---

## 接口详情

### 公共接口

#### GET /healthz

健康检查（用于负载均衡器或 K8s 探针）。

**响应（200）**：
```json
{"code": 0, "data": {"status": "ok"}}
```

**响应（503）**—— 数据库不可用时：
```json
{"code": 503, "message": "db unavailable"}
```

#### GET /.well-known/jwks.json

获取 RSA 公钥，用于本地验证 JWT 签名。

**响应（200）**：
```json
{
  "keys": [
    {
      "kty": "RSA",
      "kid": "yunhou-users-rsa",
      "alg": "RS256",
      "use": "sig",
      "n": "<base64url-encoded-modulus>",
      "e": "AQAB"
    }
  ]
}
```

> 建议缓存此响应，TTL 建议 1 小时。

#### POST /auth/refresh

刷新 Access Token。

**请求体**：
```json
{
  "refresh_token": "a1b2c3d4e5f6...",
  "app_id": "yundian"
}
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `refresh_token` | 是 | 刷新令牌 |
| `app_id` | 否 | 要访问的 App ID，不填则使用登录时的 App ID |

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "access_token": "eyJhbGciOiJSUzI1NiIs...",
    "refresh_token": "b2c3d4e5f6...",
    "user": {...},
    "subscription": {...}
  }
}
```

**`subscription.expires_at` 契约**: 自 2026-07-27 起，`expires_at` 字段在 JSON 响应中**始终存在**（不再 `omitempty`）。新激活的订阅固定为 RFC3339 时间戳（优先 `plan.interval_days` 推算，对 WeChat v3 而言是 webhook 路径上唯一可得的产物，因为 v3 NATIVE 不携带 `sub_expires_at`）。历史 NULL 行（修复前由 WeChat 激活）保持 `null`——它们在 `subscriptions.expires_at` 列上就是 NULL，isExpiredAt 仍按 "never expires" 处理。如果 BFF 想要 UI 上的"永不过期"分支，应仅在 `expires_at: null` 时显示，不再用「字段缺席」做存在性判断。

> **注意**：刷新时旧的 refresh token 会失效，必须使用返回的新 token。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid request body` | 请求体缺少 `refresh_token` |
| 401 | `invalid refresh token` | refresh token 不存在、已撤销、已轮换、已过期 |
| 401 | `user is suspended` / `user is deleted` | 用户账号被停用或已删除 |
| 401 | `user not found` | refresh token 对应的 user 行已被删除（理论不应发生；防御性兜底） |
| 401 | `app not found` / `app is inactive` | 解析得到的 `app_id` 不存在或已停用 |

> **Expired / non-active subscriptions are NOT an error.** `POST /auth/refresh` is decoupled from subscription state (login/subscription decouple, Phase 1+). A user with an expired subscription, no subscription, or a subscription that has been swept to `cancelled`/`expired` still receives a fresh token pair. The new JWT carries `scope=[]` and the response's `subscription.has_access=false`; `subscription.plan_id` is preserved as the historical plan id (empty string `""` when there has never been a subscription) so the BFF can render the renewal CTA. Operators must read `subscription.has_access` (not the HTTP status) to decide whether to show protected UI.

#### POST /auth/logout

登出，撤销 refresh token。

**请求体**：
```json
{
  "refresh_token": "a1b2c3d4e5f6..."
}
```

**响应（200）**：
```json
{"code": 0, "message": "logged out"}
```

#### POST /test/login

仅用于开发和测试环境。端点由 `PAYPAL_L3_E2E_MODE=1` 开启；未开启时始终返回 404，生产环境不得启用。

```bash
curl -X POST "https://your-yunhou-domain/test/login?plan_id=monthly" \
  -H "Content-Type: application/json" \
  -d '{"email":"dev@example.com","app_id":"yundian"}'
```

`plan_id` 查询参数、请求体中的 `email` 和 `app_id` 均必填。成功时返回 200 和标准登录 JSON（access token、一次性 refresh token、user、subscription）。状态码：缺少/非法输入或 Plan inactive 为 400；功能未开启或 Plan 不存在为 404；Plan 不接受新订阅为 409 `plan is not accepting new subscriptions`；成功为 200。

#### GET /apps/:id/plans

公共的 Plan 目录接口，**无需鉴权**（无需 `X-App-ID`、无需 JWT）。返回指定 App 当前启用且公开展示的 Plans（`is_active=true AND is_listed=true`），按 `display_order ASC, created_at ASC, id ASC` 排序。响应使用精简的 `PublicPlan` DTO，包含商业展示字段及上游渠道的 plan ID / variant ID。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "monthly",
      "name": "按月订阅",
      "price": 19.9,
      "interval_days": 30,
      "currency": "CNY",
      "trial_days": 0,
      "description": "按月订阅 ¥19.9，自动续费，可随时取消",
      "apps": ["yundian", "yundash"],
      "display_order": 10,
      "is_listed": true,
      "provider_ids": {"paypal": "P-MONTHLY"},
      "cycle": {"trial_days": 0, "billing_cycle_days": 30}
    },
    {
      "id": "yearly",
      "name": "按年订阅",
      "price": 199.9,
      "interval_days": 365,
      "currency": "CNY",
      "trial_days": 0,
      "description": "按年订阅 ¥199.9，自动续费，可随时取消",
      "apps": ["yundian", "yundash"],
      "display_order": 30,
      "is_listed": true,
      "provider_ids": {"paypal": "P-YEARLY"},
      "cycle": {"trial_days": 0, "billing_cycle_days": 365}
    }
  ]
}
```

**响应字段**：

| 字段 | 说明 |
|------|------|
| `currency` | Plan 的结算币种；取值为 `CNY` / `USD` / `EUR`。 |
| `trial_days` | Plan 定义的商业试用天数。 |
| `description` | 可空的营销文案。 |
| `apps` | 该 Plan 授权的 App ID 列表。 |
| `display_order` | 运营配置的展示顺序；数值较小的 Plan 先返回。 |
| `is_listed` | 是否出现在商业目录；当前接口只返回 `is_listed=true` 的行，但字段仍随 DTO 暴露以匹配 `model.PublicPlan` 结构。 |
| `provider_ids` | 该 Plan 在渠道侧对应的上游 plan ID / variant ID 映射。已实现的渠道键：`paypal`（来自 `apps.config.payment_providers.paypal.plan_mapping`）与 `wechat_pay`（来自 `apps.config.payment_providers.wechat_pay.plan_mapping`）；未配置的渠道键不出现。未配置任何渠道时为 `{}`（BFF 即可判定"当前 App 该 Plan 暂无可下单渠道"）。 |
| `cycle` | Provider 侧解析后的试用 + 计费周期；用于营销页核对上游配置。对应 Plan 未配置 PayPal 时为 `null`；业务试用天数仍以顶层 `trial_days`（即 `plan.trial_days`）为准。 |

`PublicPlan` 不返回管理字段 `is_active`、`accepting_new_subscriptions`、`updated_at`（`is_listed` 已作为目录字段随 DTO 暴露）。`quarterly` 当前是 legacy Plan（`accepting_new_subscriptions=false`）；目录出现不代表可以创建新订阅或订单，BFF 下单前必须处理 409。`free` 已由 Phase 2 退役并设置为 `is_active=false`、`accepting_new_subscriptions=false`，不再出现在公开 Plan 目录中。此外还存在 `trial` Plan（`is_active=true`、`is_listed=false`、`accepting_new_subscriptions=false`）——不出现在本目录，仅由服务端在首次登录时自动授予（见快速接入章节）。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 404 | `app not found` | `app_id` 不存在 |

---

### 用户接口

所有用户接口需要携带 JWT Bearer Token：

```
Authorization: Bearer <access_token>
```

#### GET /user/profile

获取当前用户信息。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440002",
    "nickname": "张三",
    "email": "user@example.com",
    "avatar_url": "https://avatars.githubusercontent.com/u/12345",
    "status": "active",
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-06-01T00:00:00Z"
  }
}
```

#### PATCH /user/profile

更新用户资料。所有字段均为可选；只更新提供的字段。

**请求体**：
```json
{
  "nickname": "新昵称",
  "avatar_url": "https://example.com/new-avatar.png"
}
```

| 字段 | 必填 | 校验 |
|------|------|------|
| `nickname` | 否 | trim 后字节长度必须在 1–100 之间（非字符数；CJK 等多字节字符按 3 字节计） |
| `avatar_url` | 否 | 必须是 HTTPS URL，**不能**带 userinfo（`user:pass@host`）或 fragment（`#...`） |

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440002",
    "nickname": "新昵称",
    "email": "user@example.com",
    "avatar_url": "https://example.com/new-avatar.png",
    "status": "active",
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-06-23T08:30:00Z"
  }
}
```

**响应（400）**—— 字段不合法：
```json
{"code": 400, "message": "nickname must be 1-100 characters"}
{"code": 400, "message": "avatar_url must be a valid HTTPS URL without userinfo or fragment"}
```

**响应（404）**—— 用户不存在（理论上不应发生，签发 token 必然对应已存在用户；如发生，JWT 主题无法解析到用户行）：
```json
{"code": 404, "message": "user not found"}
```

#### GET /user/identities

查看已绑定的社交账号。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440003",
      "user_id": "550e8400-e29b-41d4-a716-446655440002",
      "provider": "github",
      "provider_uid": "12345",
      "email": "user@example.com",
      "created_at": "2026-01-01T00:00:00Z"
    }
  ]
}
```

#### DELETE /user/identities/:id

解绑社交账号。

> 用户必须至少保留一个社交账号绑定。

**响应（200）**：
```json
{"code": 0, "message": "unbound"}
```

**响应（400）**—— 最后一个身份无法解绑：
```json
{"code": 400, "message": "must keep at least one social account"}
```

#### GET /user/subscriptions

查看用户的订阅历史（按 `created_at` 升序，包含全部状态：`active` / `expired` / `cancelled`）。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440010",
      "user_id": "550e8400-e29b-41d4-a716-446655440002",
      "plan_id": "monthly",
      "status": "active",
      "started_at": "2026-01-01T00:00:00Z",
      "expires_at": "2026-07-01T00:00:00Z",
      "created_at": "2026-01-01T00:00:00Z",
      "updated_at": "2026-01-01T00:00:00Z"
    }
  ]
}
```

> 该接口只返回订阅本身的字段；`plan_name` 等 Plan 维度的字段需通过 `/admin/plans/:id` 关联查询。

#### POST /user/subscriptions

创建订阅。仅同时满足 `price == 0`、`is_active=true`、`accepting_new_subscriptions=true` 的 Plan 允许用户自助创建；付费 Plan 必须通过支付流程创建（参见 §支付接口）。`expires_at` 字段被服务层忽略，过期时间由 `plan.interval_days` 推导（`interval_days == 0` 表示永不过期）。种子 Plan `free` 已退役且不接受新订阅，因此不能再用作自助订阅目标。

**请求体**：
```json
{
  "plan_id": "promo",
  "expires_at": "2026-07-19T00:00:00Z"
}
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `plan_id` | 是 | 订阅的 Plan ID；只接受可用、接受新订阅且 `price == 0` 的 Plan |
| `expires_at` | 否 | **忽略字段**（保留仅为向后兼容）。过期时间由 `plan.interval_days` 决定 |

**响应（201）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440010",
    "user_id": "550e8400-e29b-41d4-a716-446655440002",
    "plan_id": "promo",
    "status": "active",
    "started_at": "2026-06-23T08:30:00Z",
    "expires_at": null,
    "created_at": "2026-06-23T08:30:00Z",
    "updated_at": "2026-06-23T08:30:00Z"
  }
}
```

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid request body` | 请求体缺失或字段类型错误 |
| 400 | `invalid expires_at format, use RFC3339` | `expires_at` 字段存在但格式不合法 |
| 400 | `plan not found` | `plan_id` 不存在 |
| 400 | `plan is inactive` | Plan 已停用 |
| 403 | `paid plans require payment, cannot self-subscribe` | 试图自助订阅付费 Plan |
| 409 | `plan is not accepting new subscriptions` (`ErrPlanNotAcceptingNew`) | Plan 是 legacy/停售状态，不接受新订阅 |
| 409 | `user already has an active subscription` | 用户已有活跃订阅 |

#### DELETE /user/subscriptions/:id

取消订阅。只能取消自己的订阅；不是本人或 ID 不存在都返回 404（避免枚举）。

**响应（200）**：
```json
{"code": 0, "message": "cancelled"}
```

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `already cancelled` | 订阅已经处于 `cancelled` 状态 |
| 404 | `subscription not found` | ID 不存在或不属于当前用户 |

#### POST /user/usage/heartbeat

使用统计心跳（设计文档见 yunhou-terminal 仓库 `docs/superpowers/specs/2026-09-04-usage-analytics-design.md`）。登录客户端（kaya）每 5 分钟上报一拍应用存活心跳；断网时客户端缓冲，恢复后批量补发（≤100 条/请求）。**未登录用户不上报**；payload 刻意不含 nickname/email/会话内容等任何 PII，身份只从 JWT 取（`sub` → user_id、`app_id`），客户端自报身份无效。

**限流**：独立桶 30 次/分钟（突发 10），**按用户**（JWT subject）而非按 IP——同一 NAT 后的用户互不挤占。

**请求体**：

```json
{
  "beats": [
    {
      "client_event_id": "3f6b0d4e-7c2a-4c1a-9a4b-2f2c0d5e8a11",
      "occurred_at": "2026-09-04T10:00:00+08:00",
      "local_date": "2026-09-04",
      "active_seconds": 300,
      "platform": "macos",
      "app_version": "2.1.14"
    }
  ]
}
```

| 字段 | 说明 |
|---|---|
| `client_event_id` | 每拍一个 UUIDv4，幂等键：`(user_id, client_event_id)` 唯一约束，重试/补发的重复拍会被吞掉（仍返回 200） |
| `occurred_at` | 拍发生时刻（RFC3339） |
| `local_date` | **客户端本地日期**（YYYY-MM-DD），为兼容客户端保留的上报字段；admin 统计按 `occurred_at` 和请求 `tz` 归日，不使用该字段决定日界 |
| `active_seconds` | 距上次成功心跳的存活秒数，客户端每拍封顶 300；服务端接受 0–3600 |
| `platform` | `macos` / `windows` / `linux` |
| `app_version` | 客户端版本号（≤64 字符） |

**响应（200）**：

```json
{"code": 0, "data": {"accepted": 2, "inserted": 1}}
```

`accepted` 为本次通过校验的拍数，`inserted` 为实际落库数（二者之差即被幂等约束吞掉的重复拍）。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `beats is required` / `too many beats` / `invalid client_event_id` / `invalid local_date` / `active_seconds out of range` / `invalid platform` / `invalid app_version` | 请求体或字段越界 |
| 401 | （JWTAuth 统一返回） | 未携带或过期 JWT |
| 429 | `too many requests` | 超过每用户 30 次/分钟 |

---

### Kaya Coding Plan 客户接口（模型 API 套餐）

Coding Plan 是独立于 Kaya 会员的模型 API 商品（`product_code=coding-plan`）。本节是 Website 客户控制台的对接契约；完整机器可读契约见
[docs/api/kaya-coding-plan.openapi.yaml](api/kaya-coding-plan.openapi.yaml)，七个代表状态的响应 fixture 见 [docs/api/fixtures/](api/fixtures/)（零额度、未激活、耗尽、已过期、预占中、跨月、待核对）。

**交付导航（2026-09 Task 16 起）**：Website 一站式交接文档见
[docs/api/kaya-coding-plan-website-handoff.md](api/kaya-coding-plan-website-handoff.md)
（客户/运营接口清单、Cookie/BFF 身份传递、权限矩阵、分页与错误码、三窗
口卡片各态、BFF 不持上游明文凭据/不重新定价的硬约束）；官方 SDK 请求
形状 fixture（Claude Code / Codex 契约核对用）见
[docs/api/fixtures/client/](api/fixtures/client/)；灰度/回滚/升级与故障
演练实测、压测结论、真实客户端联调前置待办见
[docs/runbooks/kaya-coding-plan-rollout.md](runbooks/kaya-coding-plan-rollout.md)。

**全局约定**

- 全部端点需用户 JWT（`Authorization: Bearer`）；只有本人可查自身 Key/配额/用量/订阅 —— 端点不接收用户/账户 ID 参数，所有权永远来自 JWT 身份。
- **64 位额度/金额一律十进制整数字符串**（如 `"used": "200000"`），避免 JS 大整数精度丢失；额度单位 `microcredit`。token/请求计数为 JSON 整数。
- 时间一律 RFC3339 UTC；额度周期由服务端锚点推导，客户端切时区不改变额度。
- **窗口展示语义**：三窗口 `[start, end)`；五小时窗口未激活时 `window_start`/`resets_at` 为 null 且 `activation=on_first_consumption`；禁用窗口 `disabled=true` + `limit=null`（缺失**不等于**无限额度）。
- **读口径**：`/user/model-quotas` 是当前**权威**额度状态（`as_of` 即读取时刻，可直接用于展示剩余额度）。`/user/model-usage/*` 是历史统计，带 `as_of`/`complete_through` 截止时刻；统计不得用作实时放行依据。
- **用量来源**：`inference_requests`/`inference_usage_records`/`inference_ledger_entries`；`usage_events` 心跳表（客户端活跃信号）**不是**模型用量来源。
- **计量完整性**：每请求 `usage_status` ∈ `reported`/`estimated`/`unknown`/`pending`；token 桶 `null` = 未报告（未知 ≠ 0）；待核对请求 `status=reconciliation_required`，预占保留、未结算金额为 null。

#### `GET /user/model-quotas` — 三窗口额度（权威）

返回当前权益的三窗口 `used`/`reserved`/`remaining`、`window_start`/`resets_at`（前端无需计算窗口）、权益有效期（`entitlement.effective_from/effective_to`）与当前阻断 `blocked_by`。多个窗口同时阻断时全部返回（各带准确 `resets_at`）；恢复时刻未知时 `resets_at=null`（不编造倒计时）。`blocked_by` 的 `reason` ∈ `quota_exhausted`/`entitlement_expired`/`entitlement_revoked`/`entitlement_superseded`/`entitlement_not_yet_effective`/`no_active_entitlement`/`account_not_active`。

#### `GET /user/model-usage/summary` — 用量分组聚合 + 日序列

参数：`from`/`to`（RFC3339，缺省最近 30 天，跨度最大 92 天）、`group_by=model|key`（默认 model）、`model_id`/`api_key_id`（可选收窄）。返回分组聚合（请求计数、计量完整性计数、金额、token 桶合计）+ UTC 自然日序列 `series`。`group_by=key` 时 `api_key_id=null` 的组是无 Key 的 JWT/facade 调用。

**金额口径（账本派生）**：`charge_micros` = Σ 原始 charge 分录（不可变；修正/作废不重写它）、`reversed_micros` = Σ 冲正（作废 = 全额冲正）、`adjusted_micros` = Σ 请求级调整签名合计（debit 正 / credit 负，修正补差与运营补偿均计入）、`net_micros` = charge − reversed + adjusted（作废后净额为 0，不为负）。`series` 桶与分组同一口径。

#### `GET /user/model-usage/requests` — 请求明细分页

参数：`from`/`to` 同上，`model_id`/`api_key_id` 过滤，`limit`（1–100，默认 50），`cursor`（上一页 `next_cursor`，不透明 keyset 游标，持续写入下不跳行；最后一页为 null）。每行：`request_id`、`model_id`、`api_key_id`/`key_name`/`key_prefix`、`status`、`usage_status`、`reserved_micros`/`charge_micros`/`reversed_micros`/`adjusted_micros`/`net_micros`（同一账本派生口径）、`tokens`、`created_at`/`admitted_at`/`completed_at`。

#### `GET /user/model-subscriptions` — Coding Plan 套餐与权益

返回 `subscriptions`（仅 coding-plan，全部状态，最新在前）、`entitlements`（当前与已停用权益，`source` 记录 grant 来源：`subscription`/`order`/`grant`；grant 细分 `bundle_gift`（kaya 会员捆绑）/`migration_gift`（迁移赠送）/`other`）、`kaya_membership`（旧会员活跃标记，命名空间隔离；无活跃会员为 null）。旧会员详情仍由 `GET /user/subscriptions` 提供；**上游供应商账号不出现在任何字段中**。

#### `/user/api-keys` — 客户 Key 自管

`POST /user/api-keys`（明文仅创建响应出现一次）、`GET`（分页，永不携带明文）、`GET/PATCH /user/api-keys/:id`（`PATCH` 显式 `null` 清除可选约束）、`DELETE`（幂等撤销，下一次 `/v1` 调用即生效）。字段与错误形状见 OpenAPI 文件。

Key 可选约束字段（缺省 = 不加该约束；`PATCH` 缺席 = 不修改；`PATCH` 显式 `null` = 清除；非正整数 400）：

| 字段 | 含义 | 生效点 |
|---|---|---|
| `budget_micros` | 该 Key 的套餐 microcredit **子预算**（只收窄共享的账户额度，**不是**现金预算） | 额度准入（金额预占） |
| `rpm_limit` | 该 Key 每 60 秒的逻辑请求数 | 业务准入（速率闸门） |
| `concurrency_limit` | 该 Key 的**独立并发上限**（在途请求数） | 业务准入（并发租约，与账户/上游上限同时满足才放行） |

---

### 标准协议接口 `/v1/*` — 编程工具接入（Claude Code / Codex 等）

编程工具用客户 API Key 直连标准协议面。鉴权：`Authorization: Bearer <key>`（OpenAI 风格）或 `X-Api-Key: <key>`（Anthropic 风格，两者同值域）。同一 principal/预占/结算链贯穿所有协议面 —— 额度口径、429 语义、账本分类与协议无关。

| 端点 | 协议 | 目标客户端 |
|---|---|---|
| `GET /v1/models` | OpenAI 模型列表形状 | 通用（Anthropic 形状的模型列表端点不实现） |
| `POST /v1/chat/completions` | OpenAI Chat Completions（流式/非流式） | 通用 OpenAI SDK 客户端 |
| `POST /v1/messages` | Anthropic Messages（API 版本 `2023-06-01` 子集） | Claude Code 及 Anthropic SDK |
| `POST /v1/responses` | OpenAI Responses（流式/非流式） | Codex 及 Responses SDK |

**协议版本记录**：Anthropic Messages 按 `2023-06-01` 请求/响应/事件形状验证；OpenAI Responses 按 2025 年公开形状（`response.created`/`output_item`/`response.completed` 事件族）验证。契约级验证基于官方 SDK 请求样例与官方文档 fixture（请求/响应形状、流式事件序列、错误映射）；**真实客户端联调在 Task 16 演练环境进行**。

**能力矩阵（不支持 = 明确 400，绝不静默丢弃）**

| 能力 | /v1/chat/completions | /v1/messages | /v1/responses |
|---|---|---|---|
| 文本对话（多轮） | ✅ | ✅ | ✅ |
| 工具调用（自定义 function/custom 工具，ID 逐字保留） | ✅ | ✅ | ✅（`function_call`/`function_call_output`） |
| 推理开关 | ✅ `thinking_enabled`/`thinking.type=enabled\|disabled` | ✅ `thinking.type=disabled`；❌ 400 `enabled`（本面不产出思考块，见下） | ✅ `reasoning.effort`（`none` 显式关闭） |
| 推理档位（`reasoning_effort` / `reasoning.effort`） | ✅ `minimal`/`low`/`medium`/`high`/`xhigh`（逐字透传上游；词表外值 400） | n/a（Anthropic 协议无 effort 旋钮） | ✅ `minimal`/`low`/`medium`/`high`/`xhigh`（逐字透传上游；`none` → 关） |
| 流式 SSE | ✅（`[DONE]` 终止） | ✅（`message_stop` 终止） | ✅（`response.completed`/`response.incomplete` 终止） |
| 采样参数 | `temperature`/`top_p`/`stop`/`presence_penalty`/`frequency_penalty`/`seed` | `temperature`/`top_p`/`top_k`/`stop_sequences` | `temperature`/`top_p`/`parallel_tool_calls` |
| `tool_choice` | ✅ OpenAI 全形状 | ✅ `auto`/`any`/`none`/`tool`（`disable_parallel_tool_use` 映射 `parallel_tool_calls=false`） | ✅ `auto`/`none`/`required`/指定 function |
| 多模态（图片/文件/音频输入或输出） | ❌ 400 | ❌ 400（`image`/`document` 块） | ❌ 400（`input_image`/`input_file` part） |
| 服务端工具（web_search/computer/bash/code_execution/mcp 等） | ❌ 400（无执行面） | ❌ 400 | ❌ 400（含 `web_search_call` 等结果项与 `item_reference`） |
| 思考历史回放（`thinking`/`redacted_thinking`/`reasoning` 项） | n/a（`reasoning_content` 逐字透传） | ❌ 400（签名思考无法忠实回放） | ❌ 400（推理项无加密载荷可回放） |
| `n>1` / logprobs / prediction / 结构化输出（`response_format`、`text.format=json_*`） | ❌ 400 | n/a | ❌ 400 |
| `background:true` / 非空 `include` / `max_tool_calls` / `truncation:auto` | n/a | n/a | ❌ 400（无异步面/附加数据面；服务端静默裁剪上下文违反不静默原则） |

**多模态现状**：`/v1/*` 对外协议面本期仍显式拒绝多模态 parts（例如 `/v1/chat/completions` 收到 content 数组返回 400 `content arrays (multimodal parts) are not supported; send plain string content`），放开是后续工作。图片输入目前仅在内置 `POST /chat` 面支持（规则与限额见「Chat 接口」章节）。

**推理档位与思考回放（T8 能力路由与协议真实性）**

- **显式关闭与省略不同**：Chat 的 `thinking_enabled:false`/`thinking.type=disabled`、Messages 的 `thinking.type=disabled` 和 Responses 的 `reasoning.effort=none` 都保留关闭意图：Chat/Messages 上游收到 `thinking.type=disabled`，Responses 上游收到 `reasoning.effort=none`；省略则不发送开关，保留上游默认。Chat 同时传显式 `reasoning_effort` 时以档位为准，不再发送相冲突的开关。Chat 上游使用既有 DeepSeek 风格扩展，并非所有 OpenAI 兼容服务都支持。
- **Chat 思考对象先校验再选优先级**：`thinking` 省略或 `null` 均不指定对象；非空值必须是带 `type: enabled|disabled` 的对象。缺失、未知或类型错误的 `type` 明确 400，即使同时提供 `thinking_enabled` 或 `reasoning_effort`。合法对象与布尔开关同时提供时以布尔值为准，显式档位仍优先。
- **档位逐字保留**：客户端声明的 `reasoning_effort`（chat 面）/ `reasoning.effort`（responses 面）按 `minimal`/`low`/`medium`/`high`/`xhigh` **原样**下传上游，绝不一律折成 `medium`；词表外的值在出站前 400（不静默忽略）。未声明档位而显式开启开关时才用网关的协议默认档（OpenAI Responses 的 `medium`）。`minimal` 是最低**推理档**（OpenAI 语义），不是「关闭推理」—— 只有 `none` 才关闭；这是对旧映射（`minimal` → 关）的兼容性修正。
- **档位受上游协议能力约束**：路由层按「模型声明 → 路由能力 → adapter 能力」三层一致挑选候选。`anthropic_messages` 协议**没有** effort 旋钮（它的推理旋钮是 `budget_tokens`，另一根轴），因此带档位的请求不会落到 Anthropic 协议的上游；若**没有任何**已发布部署能承载该档位，请求在**准入之前**被明确 400（零预占、零派发）。
- **思考回放明确 4xx**：Responses 输入里的 `reasoning` 项、Anthropic 历史里的 `thinking`/`redacted_thinking` 块都无法忠实回放（本网关不实现 OpenAI 的加密推理存储，也不承载 Anthropic 的原生签名），因此**明确 400**（原生错误形状、零准入、零派发）。这是对旧「接受后丢弃」行为的**兼容性修正** —— 旧行为会让客户端以为自己的回传内容被送达了。
- **Messages 面不产出思考块**：Anthropic 的 `thinking` 块必须带上游签发的 `signature`；网关的内部形状承载不了签名，旧实现伪造 `signature: ""` 冒充「可回放的原生签名思考」。现在本面**不渲染**思考块，显式开启 thinking 的请求 400，普通文本/工具流照常可用。要推理请用 `/v1/chat/completions`（`reasoning_content`）或 `/v1/responses`（`reasoning` 摘要）。

**能力路由（模型声明 → 路由能力 → adapter 能力三层一致）**

| 层 | 载体 | 语义 |
|---|---|---|
| 模型声明 | `inference_models.input_modalities` | 缺省放行（`["text","image"]`）；显式声明不含 `image` 的模型拒绝带图请求（400，先于准入） |
| 路由能力 | `inference_model_routes.capabilities` | 空 = 全部能力；非空是**限制性**清单，缺 `image` 的路由不承载带图请求。词表封闭（`tools`/`reasoning`/`image`）：写面与发布闸拒绝词表外的名字，已发布快照里的未知名字被忽略（旧目录仍可加载，存量行不自动改写） |
| adapter 能力 | `domain.AdapterCapabilities.Images` / `.ReasoningEfforts` | 上游协议能不能表达：不能表达的部署**不参与候选**（不是等出站前才失败） |

因此内置 `POST /chat` 的带图请求只会落到兼容图片的上游协议（`openai_chat` / `anthropic_messages`）；第一候选是不支持图片的 `openai_responses` 时它被**跳过**；而当**没有任何**兼容候选时，请求在准入前被明确 400（零预占、零派发）。纯文本请求的候选集合**不受影响**。

**模型选择器与派发同源**：`GET /chat/models`（以及 legacy `/chat` 的 picker）
透出的 `input_modalities` 现在是「目录声明 ∩ 派发能力」—— 声明了 `image`
但已发布部署里没有能承载图片的协议时，列表**不再 advertise image**（否则
picker 让客户发图、网关在准入前当场 400）。判据与派发共用 routing 的同一个
能力判定（`routing.CompatibleDeployments`），不另立规则。

**存量路由能力清单被有意收窄（T8）**：路由 `capabilities` 的词表封闭后，
存量**非空**清单（例如 `["tools","reasoning"]`）里没有 `image` → 不再承载
带图请求，相应模型也不再 advertise 图片能力。空清单（存量默认）行为不变。
运营修法见 `docs/runbooks/kaya-coding-plan-operations.md` §`capabilities`。

**上游协议 × 能力（服务端侧：适配器能表达什么）**

| 上游协议 | 文本 | 工具 | 图片 | 思考出站 / 思考回放入站 |
|---|---|---|---|---|
| `openai_chat` | ✅ | ✅（`function` 定义） | ✅（`image_url` part 逐字透传） | 出站 ✅（`reasoning_effort` 逐字 / `thinking` 开关）；回放 ✅（`reasoning_content` 逐字透传） |
| `anthropic_messages` | ✅ | ✅（`custom` 工具） | ✅（`image` 块） | 出站 ✅（`thinking.budget_tokens`；**无档位旋钮**）；回放 ❌ 400（签名/脱敏思考块无法忠实回放） |
| `openai_responses` | ✅ | ✅（扁平 `function`） | ❌（协议能表达 `input_image`，但本适配器未翻译图片 → 能力路由**跳过**该候选；模型无其它兼容部署时准入前 400） | 出站 ✅（`reasoning.effort` 逐字）；回放 ❌ 400（`reasoning` 项无加密载荷可回放） |

**客户端入口 × 上游协议 × 能力（可执行的支持矩阵）**

矩阵的每一格要么**支持**（200 + 上游真的收到请求），要么**明确拒绝**（协议原生 400 + 零准入 + 零派发）。可执行版本见 `internal/inference/httpapi/t8_capability_matrix_test.go`（`TestCapabilityMatrix_ClientEntryByUpstreamProtocol` 与 `TestCapabilityMatrix_SSETermination`）。

| 客户端入口 | 上游协议 | 文本 | 工具 | 图片 | 思考回放 |
|---|---|---|---|---|---|
| `/v1/chat/completions` | `openai_chat` | ✅ | ✅ | ❌ 400（入口是文本子集） | ✅（`reasoning_content` 逐字透传） |
| `/v1/chat/completions` | `anthropic_messages` | ✅ | ✅ | ❌ 400 | ✅（`reasoning_content` 逐字透传） |
| `/v1/chat/completions` | `openai_responses` | ✅ | ✅ | ❌ 400 | ✅（`reasoning_content` 逐字透传） |
| `/v1/messages` | `openai_chat` | ✅ | ✅ | ❌ 400（`image`/`document` 块） | ❌ 400（签名思考） |
| `/v1/messages` | `anthropic_messages` | ✅ | ✅ | ❌ 400 | ❌ 400（签名思考） |
| `/v1/messages` | `openai_responses` | ✅ | ✅ | ❌ 400 | ❌ 400（签名思考） |
| `/v1/responses` | `openai_chat` | ✅ | ✅ | ❌ 400（`input_image`/`input_file` part） | ❌ 400（`reasoning` 项） |
| `/v1/responses` | `anthropic_messages` | ✅ | ✅ | ❌ 400 | ❌ 400（`reasoning` 项） |
| `/v1/responses` | `openai_responses` | ✅ | ✅ | ❌ 400 | ❌ 400（`reasoning` 项） |
| `POST /chat`（Kaya） | `openai_chat` | ✅ | ✅ | ✅ | ✅（`reasoning_content`） |
| `POST /chat`（Kaya） | `anthropic_messages` | ✅ | ✅ | ✅ | ✅（`reasoning_content`） |
| `POST /chat`（Kaya） | `openai_responses` | ✅ | ✅ | ❌（该协议不支持图片 → 候选被跳过；模型无其它兼容部署时准入前 400） | ✅（`reasoning_content`） |

矩阵的四个维度还有三条横向约定：

- **SSE 完整结束**：客户端流以**本协议**的终止标记收尾（chat `data: [DONE]`；messages `message_stop`；responses `response.completed`/`response.incomplete`）。
- **SSE 半截 EOF**：上游流在终止标记之前断开 → 客户端流注入**本协议的**原生错误事件（chat 内联 `{"error":…}`；messages/responses `event: error`），且**绝不**出现终止标记（残缺答案不得被渲染成完整答案）。
- **多轮工具 + 会话链归属**：工具调用 ID 多轮逐字保留；`previous_response_id` 引用他人/过期/`store:false` 的响应一律 404（`previous_response_not_found`，不泄漏存在性），网关自建 transcript 回放**不含**推理项。

**接受但不保证生效的字段（已在文档明示，非静默丢弃）**：`metadata`（客户端标记，不消费）、`cache_control`（成本提示，上游不保证生效）、`tool_result.is_error` 标志（无对应上游字段，错误文本照常传递）。模型未声明支持工具/推理时携带对应字段 → 400（先于任何计费）。

**用法/用量映射**：Messages 面 `usage.input_tokens` 不含 cache_read（Anthropic 口径），`cache_read_input_tokens`/`cache_creation_input_tokens` 单列；Responses 面 `input_tokens` 含 cached（OpenAI 口径）+ `input_tokens_details.cached_tokens`。流式 `message_start.usage` 是协议占位（0/0），真实值在终止 `message_delta.usage`（含 `input_tokens`，当前 Anthropic SDK 的 `MessageDeltaUsage` 支持该字段）。非流式响应在上游确实未报 usage 时不伪造 usage 字段。

**部分用量**：上游只报告部分计数时，三个入口的口径不同。**Chat** 保留已知字段与显式 `0`，未知主计数或明细字段省略、不补零：上游 `total_tokens` 原样保留，没有报告总量时仅在 input/output 两个主计数都已知且非负、相加不溢出时推导，否则省略。**Messages** 的 `usage.input_tokens` 与 `usage.output_tokens` 恒存在，未知的必填值补 `0`；可选的 `cache_read_input_tokens`/`cache_creation_input_tokens` 未知时仍省略。**Responses** 的 `usage.input_tokens`、`usage.output_tokens`、`usage.total_tokens`、`usage.input_tokens_details.cached_tokens`、`usage.output_tokens_details.reasoning_tokens` 恒存在，未知的必填值补 `0`：可用的上报总量原样保留，否则按公开面（已补零）的 input/output 计数推导，相加溢出或非法时回落为 `0`。Anthropic 上游转 Responses 时，已知 input 加入 cache_read/cache_creation 后按同一规则重新推导总量，未知 input 不由缓存明细补出。无法得到非负 int64 的缓存转换字段在内部保持未知，不截零、不溢出 —— 只有公开面的必填计数回落为 `0`，该 `0` 只表示「未测到」，不能据此断言实际用量为零。仅有总量或缓存明细不能反推计费主计数。Messages 的初始流式 0/0 占位不变，最终用量才是计量事实；上游整体未报 usage 时不伪造 usage 字段；数据库中的未知桶仍为 NULL，金额与 TPM 仅按实际已知桶结算。

**流式中断语义（三协议一致）**：协议终止标记（`[DONE]`/`message_stop`/`response.completed`）是唯一干净结束；上游中断时向流内注入该协议的原生错误事件（chat：内联 `{"error":...}` 块；messages：`event: error`；responses：`event: error`）后结束，**绝不伪造终止标记**。已读用量照常结算（estimated）；未读用量挂起核对（不记零）。

**非流式输出保序**：Anthropic/Responses 上游的非空文本若出现在工具调用之后（如「文本 → 调用 → 文本」或「调用 → 文本 → 调用」），内部 Chat 形状无法忠实保序，三个 `/v1` 推理入口均返回 **502**，不返回改写后的答案，也不持久化 Responses 会话链。OpenAI 错误码为 `upstream_response_invalid`，Messages 使用 `api_error`。这是**已经执行**的请求：已报 usage 按 reported 结算，缺失 usage 按完整输出内容估算，TPM 同步结算；网关不重放、不切换上游。客户端主动重试属于另一次可能计费的调用。文本在调用之前、空文本穿插调用之间仍支持。

**Responses 拒绝与失败输出**：上游 Responses 的 `refusal` 无法忠实映射到内部 Chat 形状，因此明确返回翻译错误，不改为空成功；非流式返回 502，流式返回协议原生错误且不发送成功终态，也不保存响应链。HTTP 200 内的非流式 `status: failed` 同样保留上游响应 ID 和用量证据后返回错误。完整收到的拒绝响应按已报 usage 或实际观察的输出字节估算结算，拒绝文本的累计快照不重复计量；流式错误后继续读取的 usage 保留，但计量来源仍标为 estimated。只有拒绝片段后裸 EOF、且没有 usage 或完成事件时，仍冻结预占并挂起核对，不按零结算、不重放。

**Responses incomplete 原因**：仅 `max_output_tokens` 和 `content_filter` 可忠实转换；`incomplete_details` 或 `reason` 缺失、为 null、空值或未知值时，非流式返回 502，流式只发一次原生错误，不输出成功终态或响应链。已经输出的有效文本不撤回，正常增量中的 `finish_reason:null` 不代表成功结束。终止事件与响应对象的非空 `status` 冲突时也明确拒绝。完整拒绝仍保留响应 ID、用量和输出消费证据，不重放；流式后续 usage 继续计量。若之后发生真正的上游 `error`、失败响应或读取错误，则完整拒绝证据失效，后来的完成事件不能恢复它：无 usage 时仍冻结金额和 TPM 预占、挂起核对，不以零用量结算；已读 usage 则按 estimated 结算。

**Chat 上游拒绝输出**：`openai_chat` 上游的 `message.refusal` / `delta.refusal` 在 `/v1/chat/completions` 与 Kaya `/chat` 保持原样透传，拒绝文本计入缺失 usage 时的输出估算。转换到 `/v1/messages` 或 `/v1/responses` 时无法忠实表示，因此非流式返回 502，流式只发一次原生错误，不发送后续内容或成功终态，也不保存响应链；同一分块内的拒绝在输出该分块内容前判定。空字符串仍表示拒绝，省略或 `null` 不表示拒绝。拒绝后继续读取上游以保留晚到的 usage；完整结束可按已观察输出估算，裸 EOF 且无 usage 时冻结预占并挂起核对。真正的上游错误优先于完成标记，不能被后续 `[DONE]` 改成完整拒绝响应；不自动重放或切换上游。

**工具参数保真**：Responses 的 `function_call.arguments` 原样保留，包括空字符串和截断的 JSON，绝不补成 `{}`；这类无效 JSON 不可作为输入回放，也不落可引用的会话链。有效 `null`、标量和数组仍可在 Responses 中回放。Messages 的历史 `tool_use.input` 必须是完整 JSON 对象，否则入口 400；上游生成的工具参数为空、截断或非对象时，非流式返回 502，流式只发一次原生错误且不发送成功终态，继续读取晚到用量。Messages 同样明确拒绝多 choice 输出，不将不同 choice 的工具索引合并。对象转换保留大整数精度，不经浮点数解析；流式 `content_block_start.input:{}` 只是占位，最终参数以实际片段为准。这些已执行调用保留消费证据、不自动重放；完整拒绝可估算结算，真正的上游错误或裸 EOF 不获得完整拒绝证据。

**Responses 会话链（`previous_response_id`）**：成功响应（`store` 缺省 true）仅在完整规范 items transcript 可忠实回放且不超过 4 MiB 时，持久化截至本轮的 transcript + 账户归属 + 实际服务账号（24h TTL）。若合并后的输入/输出包含无法保序转换的历史，例如工具调用后、工具结果前仍有 assistant 文本，则本轮不落链、不建立新会话绑定；流式输出顺序、成功终态、usage 和结算不变，已有父链不受影响。引用链的请求 = transcript 回放（既有上下文 + 新输入），并经粘性会话绑定钉住同一上游账号；账号失效时显式迁移（旧绑定终止 reason=migrated + 新绑定同事务建立），**绝不静默换号续接**。`store:false`、超限或不可回放的响应均不落链；引用不存在/过期/他人或未落链的响应一律 404（`previous_response_not_found`，不泄漏存在性）。`GET /v1/responses/{id}`（OpenAI stored-response 读取面）不实现。

**限制**：请求体 ≤1 MiB；消息/输入项 ≤512；工具 ≤128（总 ≤256 KiB）；模型 id ≤128 字符。Messages 面 `max_tokens` 必填（Anthropic 语义）。

**业务速率限制（RPM/TPM，跨实例共享）**

推理入口（`/v1/*` 与 `/chat` facade）统一受一组业务速率上限约束。判定发生在**业务准入**里：计数持久在 PostgreSQL，多实例、多 Key、`/chat` 与 `/v1` 共享同一份账户计数（鉴权中间件只做认证，不再自行扣次）。

| 限制 | 口径 | 来源 |
|---|---|---|
| 账户 RPM | 每个计费账户每 60 秒的**逻辑请求**数 | `INFERENCE_ACCOUNT_RPM`（全局；0 = 关闭该桶） |
| 策略 RPM | 同上，取值来自**当前选中的权益策略** | 配额策略 `rpm_limit`（null = 不加该限制） |
| Key RPM | 每个客户 Key 每 60 秒的逻辑请求数 | Key `rpm_limit`（null = 不加该限制） |
| 策略 TPM | **账户级**：60 秒窗口内已结算的归一化 token + 全部在途预占 | 配额策略 `tpm_limit`（null = 不加该限制） |

- 三个 RPM 上限是**同时满足**的硬上限；账户级计数**跨 Key、跨 `/chat` 与 `/v1` 共享**；切换套餐（策略版本切换）**不重置**这一分钟的消费。
- 计数口径：一个**逻辑请求**计 1 次（内部上游重试不重复计）；准入事务失败**不计数**；**准入成功后上游失败仍然计数**。
- TPM 预占 = 准入的输入上界 + 强制输出 cap；结算按真实/明确估算值校正，**实际超过预占时按实际总量计**（不截到预占值）；长流跨过 60 秒窗口仍保留在途预占（不会因为窗口滚动而释放）。
- 超限答复：HTTP **429**，错误码 `rate_limited`。它与金额额度耗尽（`quota_exceeded`）**严格分开** —— 充值、切换 PAYG 或套餐外消费**不能**绕过速率限制。`Retry-After` 仅在**每个**阻断约束都有可确定恢复时刻时返回（因在途 TPM 等无法确定的场景不编造倒计时）。
- `GET /v1/models`、`GET /chat/models` 不进入业务准入，**不占用** RPM/TPM（外围每 IP 防滥用保护仍在）。
- 认证失败、模型未授权、请求形状非法的请求**不进入**业务准入（不占额度）。
- 数据库不可用时网关 **fail closed**：拒绝新的推理请求并返回 HTTP **503** `service_unavailable` —— 绝不会伪装成"额度耗尽"。

**`/v1/*` 的错误形状（协议原生，绝不套管理 envelope）**

`/v1/*` 的每个入口按**它自己说的协议**渲染错误；通用中间件（外围每 IP 防滥用桶）也遵守同一约定 —— 它拒绝请求时给的是协议原生形状，不是 `{code,data,message}` 管理 envelope。

| 入口 | 错误形状 | 429 的业务区分落在哪 |
|---|---|---|
| `POST /v1/chat/completions`、`POST /v1/responses`、`GET /v1/models` | OpenAI 原生 `{"error":{"message","type","code"}}` | `error.code`：`rate_limited`（业务速率）/ `quota_exceeded`（额度耗尽）/ `insufficient_balance`（余额或支出上限不足）/ `insufficient_capacity`（并发上限已满）；`error.type` 恒为 `rate_limit_error` |
| `POST /v1/messages` | Anthropic 原生 `{"type":"error","error":{"type","message"}}` | Anthropic 原生形状**没有 code 字段**：业务区分落在 `error.message`（`rate limit exceeded: blocked by …` / `quota exceeded: blocked by …` / `… at concurrency limit …`），`error.type` 恒为 `rate_limit_error` |

- **外围每 IP 防滥用桶**（60 次/秒，突发 120）挂在 `/v1` group 外层：它的拒绝同样是协议原生形状（`rate_limit_error` / `rate_limited`），带 `Retry-After`，且发生在鉴权与准入之前 —— 客户端只会看到这个答复，请求从未出站、零计费。
- **`Retry-After` 只在每个阻断条件都有可确定恢复时刻时给出**（设计 §9.1：未知恢复不能编造倒计时）。已知的两种"不可确定"：账户级 TPM 被**在途**预占卡住（真实消耗未知）；Key 的**累计预算** `budget_micros` 耗尽 —— 它不按周期清零，**窗口重置永远解不开它**，因此它与窗口同时阻断时答复**不带** `Retry-After`（错误 message 会点名 `key budget exhausted`）。
- 三类限制的错误码严格分开：业务速率 `rate_limited`、金额额度 `quota_exceeded`（含余额/支出上限不足 `insufficient_balance`）、并发 `insufficient_capacity`。充值/切换 PAYG/换套餐只能解开**金额**那一类；速率与并发限制花钱也解不开。

**Key 级并发限制（`concurrency_limit`，跨实例共享）**

客户可以在 `/user/api-keys` 为**每个 Key** 单独设一个并发上限（`concurrency_limit`）；它与上面的速率限制是**两套独立闸门**，但共享同一个准入事务。

| 限制 | 口径 | 来源 |
|---|---|---|
| 账户并发 | 每个计费账户的在途请求数 | 权益策略 `concurrency_limit`（null = 不加该限制） |
| Key 并发 | **每个客户 Key** 的在途请求数 | Key `concurrency_limit`（null = 该 Key 不额外限制） |
| 上游账号并发 | 每个上游账号的在途请求数 | 上游账号 `concurrency_limit`（0 = 备而不用） |

- 三个上限**同时满足**才放行；Key 上限**只收窄**共享的账户权益，**绝不放宽**账户级上限。账户上限还有余量、但该 Key 的槽位已满时，请求同样被拒。
- 计数与占槽持久在 PostgreSQL（`inference_concurrency_leases`），多实例共享；上限在**准入事务内**读取并加锁 —— 抢不到槽位就**整笔回滚**（不留请求行、不留金额/速率预占）。
- 超限答复：HTTP **429**，错误码 `insufficient_capacity`（与 `rate_limited`、`quota_exceeded` 严格分开）。
- 槽位在请求**终态化之后**释放（结算/释放先于放锁）：流式、非流式、客户端断开、失败切换与 panic 路径都不残留占槽；进程崩溃时由租约 TTL 回收，槽位不会永久冻结。
- 字段语义（与 `rpm_limit` 同构）：创建时缺省 = 不加限制；`PATCH` 缺席 = 不修改；`PATCH` 显式 `null` = 清除；非正整数一律 400。
- Key 的 `budget_micros` 仍**只**表示套餐 microcredit 子预算，与本并发上限无关，也不构成现金预算。

**目录配置错误（503，非客户端错误）**

已发布目录里可能残留**未实现**的配置。这类配置「可读但不可用」：旧的已发布
版本仍能被加载（否则整个目录变砖），但相关路由被标记为不可调度 —— 绝不静默
当成已实现的策略。

| 情形 | 客户看到的 | 是否计费/出站 |
|---|---|---|
| 模型的**全部**路由都带着未实现的 `pool_strategy`（`least_loaded` / 通用 `session_sticky`；常规池只支持 `round_robin`） | HTTP **503** `upstream_unavailable`（Anthropic 面为 529 `overloaded_error`），message 点名路由与替代配置 | 零预占、零出站、零计费（失败发生在业务准入之前） |
| 模型的**部分**路由带着未实现的 `pool_strategy` | 正常服务（只用支持集内的路由），运维侧收到告警 | 正常计费 |
| 当前权益策略仍带未实现的 `overage_policy=clamp_if_declared` | HTTP **503** `service_unavailable`，message 点名策略名与版本 | 零预占、零出站、零计费 |

这两种 503 都是**服务端配置问题**，不是额度、不是速率、不是客户端请求形状问题
（客户端请求合法）。客户端 SDK 看到 503/529 的常规退避重试是安全的，但重试在
运营修好目录并重新 publish 之前不会成功 —— 运营侧的修法见
`docs/runbooks/kaya-coding-plan-operations.md`「配置支持集（T7）」。

**WebSocket**：不实现 —— 目标接入（Claude Code / Codex）均走 HTTP SSE，无 WebSocket 需求。

---

### Chat 接口

Chat 代理接口让消费端（如 kaya）**无需配置任何 LLM Key** 即可获得对话能力：客户端携带用户 JWT 调用，服务端用自己持有的上游 API Key 代为调用模型，并把流式响应统一翻译成 OpenAI 兼容的 SSE 格式转发给客户端。服务端支持**多模型目录**：运营方通过 `LLM_PROVIDERS_JSON` 配置多个 provider（OpenAI 兼容协议或 Anthropic 协议）与多个逻辑模型；未配置 `LLM_PROVIDERS_JSON` 时回退到旧的 `DEEPSEEK_*` 三件套（合成单模型目录：路由与鉴权行为与之前一致，但响应流末尾会**新增一个 usage chunk**——旧客户端必须能跳过 `choices` 为空数组的 chunk，见下文解析规则）。**每个请求都消耗 yunhou 侧的模型额度**，因此本接口：

- 要求 JWT 认证（与 `/user/*` 同级，引擎级挂载在 `POST /chat`）；
- 要求有效订阅：订阅未过期、Plan 处于激活态且 `plan.apps` 包含 JWT 的 `app_id`（与登录时 `has_access` 同一判定矩阵），否则 403；
- 独立限流桶 10 次/秒、突发 20（按 IP，与其他接口桶隔离）；
- 受与 `/v1/*` **同一组**业务速率限制（账户/策略/Key 的 RPM 与账户级 TPM，跨实例共享；见「标准协议接口」章节的表格）—— 套餐、PAYG 与套餐外三条扣费路径适用同一组限制；
- 受**同一组**业务并发限制（账户级权益策略并发上限 + 上游账号并发，跨实例共享）；`/chat` 以用户 JWT 调用、**没有客户 Key**，因此不存在 Key 级并发上限（Key 级上限只作用于 `/v1/*` 的客户 Key）；
- 服务端未配置 `LLM_PROVIDERS_JSON` 且未配置 `DEEPSEEK_API_KEY` 时整体返回 404（未启用）。

#### POST /chat

**请求体**：

```json
{
  "session_id": "sess-uuid-or-any-opaque-id",
  "messages": [
    {"role": "system", "content": "你是一个简洁的助手"},
    {"role": "user", "content": "你好"}
  ]
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `messages` | 是 | 对话消息数组，OpenAI 兼容格式；`role` 取值 `system` / `user` / `assistant` / `tool`。kaya 自行维护会话历史，每次请求携带完整上下文（服务端无状态代理） |
| `model` | 否 | 逻辑模型 ID（≤64 **字节**），取值来自 `GET /chat/models` 返回的 `id`。省略时使用目录的默认模型（`default_model`）；旧客户端不传该字段行为不变 |
| `session_id` | 否 | 会话标识（≤64 **字节**），仅用于服务端访问日志按会话分组，不参与任何业务逻辑 |
| `tools` | 否 | OpenAI 兼容的 function/tool schema 数组，原样透传到上游 `tools` 字段；服务端不解析内容，只限制条数与总大小。省略即为纯对话 |
| `thinking_enabled` | 否 | 布尔值；`true` 请求启用推理，`false` 显式关闭，省略保留上游默认值。Chat 上游使用 DeepSeek 风格 `thinking: {"type": "enabled" \| "disabled"}`（不支持该扩展的 provider 可能 400 → 客户端收到 502）；Anthropic 上游使用同名开关，开启时默认 `budget_tokens=4096`，预算必须小于输出 cap，不够时明确拒绝而不抬高 cap；Responses 上游映射为 `reasoning.effort=medium` / `none`。开启后 chunk 的 `delta` 可能出现 `reasoning_content`，客户端不展示时可忽略 |

**图片输入（多模态）**：`messages[].content` 除纯字符串外，还接受 OpenAI 兼容的 parts 数组——`[{"type":"text","text":"..."},{"type":"image_url","image_url":{"url":"..."}}]`，`text` 与 `image_url` 可任意混排（parts 中的文本拼接后与字符串 content 同等计量与审计）。规则：

- 图片只允许出现在 `user` 消息（`system` / `assistant` / `tool` 轮带图 → 400）；
- `image_url.url` 支持两种形态：`https?://` 公网 URL（**原样透传**给上游模型，本服务不抓取、不代理，URL 可达性由上游保证）或 `data:image/<type>;base64,...` 内联数据；
- data URI 声明的类型限 `image/png` / `image/jpeg` / `image/jpg` / `image/gif` / `image/webp`，且解码后的 magic bytes 必须与声明类型一致（不一致 → 400，防止以图片名义夹带任意字节）；
- 数量与大小按 **wire 字节**计（data URI 即 base64 字符数，URL 即字符数）：每请求 ≤4 张、单张 `image_url` ≤1 MiB、全部图片合计 ≤3 MiB；
- 所选模型显式声明为纯文本（目录 `input_modalities` 不含 `"image"`，如 `["text"]`）时携带图片 → 400 `the selected model does not support image input`（先于任何上游调用，不产生计费）。未声明 `input_modalities` 的模型**缺省放行**图片（等效 `["text","image"]`）。客户端用 `GET /chat/models` 返回的 `input_modalities` 判定哪些模型允许发图。
- **能力路由（T8）**：带图请求只会落到**能表达图片**的上游协议（`openai_chat` / `anthropic_messages`）；不支持图片的协议（`openai_responses`）即使排在故障转移顺序的第一位也会被**跳过**。若该模型的**全部**已发布部署都不兼容图片，请求在**准入之前**被明确 400（零额度预占、零速率计数、零派发、零上游字节），而不是先占额度再失败。
- **图片 token 是估算，不是通用上界**：准入按每张图 1105 token（OpenAI high-detail 最坏情形 85 + 170×6 tiles）**预留**额度，结算以**上游真实上报**的 usage 为准（`source=reported`）；只有上游确实没报 usage 时才走估算路径（`source=estimated`，可被后续真实证据更正）。1105 **不是**对所有模型/供应商成立的数学硬上界 —— 视觉 token 的计费口径由供应商定义（分块、缩放、是否计入缓存/推理桶各不相同），同一张图在不同供应商的计量可相差数倍。本网关**无法**校验供应商的视觉口径，只能如实转述其上报值（未解决的供应商计量边界见验证 runbook 的 T8 记录）。
- **审计与日志**：图片 base64 永远不进审计行、错误文案或日志（`ChatMessage.ContentParts` 带 `json:"-"`，审计只落拼接后的文本）；错误与日志不含用户完整对话。

**限制**（超出返回 400）：请求体整体 ≤8 MiB；1–20 条消息；每条 `content` ≤4 MiB 字节（`len()` 字节数，CJK 每字约 3 字节；parts 数组按拼接后的文本计），其中 `system` 消息走独立上限 ≤32768 字节；全部消息总字节数 ≤4 MiB。`content` 一般非空，例外：`role=tool` 与携带 `tool_calls` 的 `assistant` 轮允许空 content。`tools` 至多 16 个、总序列化大小 ≤32 KiB，且每个元素必须是 JSON 对象。图片限额见上文「图片输入」段。

**Anthropic 协议模型的历史约束**（仅当所选 `model` 路由到 Anthropic 协议 provider 时适用；OpenAI 协议模型无此约束）：剔除 `system` 消息后历史不能为空（纯 system 请求会被拒），且首条非 system 消息必须是 `user` 轮。违反时返回 400 `chat request shape is not supported by the selected model`。

**响应（200）**：`Content-Type: text/event-stream`，无论上游是 OpenAI 兼容协议还是 Anthropic 协议，服务端统一翻译成 OpenAI 兼容的 `chat.completion.chunk` SSE 事件：

```
data: {"id":"chatcmpl-xxx","object":"chat.completion.chunk","choices":[{"delta":{"role":"assistant"},"finish_reason":null}]}

data: {"id":"chatcmpl-xxx","object":"chat.completion.chunk","choices":[{"delta":{"content":"你"},"finish_reason":null}]}

data: {"id":"chatcmpl-xxx","object":"chat.completion.chunk","choices":[{"delta":{"content":"好"},"finish_reason":null}]}

data: {"id":"chatcmpl-xxx","object":"chat.completion.chunk","choices":[{"delta":{},"finish_reason":"stop"}]}

data: {"object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":2,"total_tokens":14}}

data: [DONE]
```

解析规则（kaya 端务必遵守）：

- 按 `data: ` 前缀解析 JSON；`data: [DONE]` 表示流正常结束。
- **跳过 `choices` 为空数组的 chunk**——那是终结 usage chunk，只携带 token 统计（`usage.prompt_tokens` / `completion_tokens` / `total_tokens`，可用于展示本次消耗）；**严禁直接对 `choices` 取下标 0**。
- 首个 chunk 可能只有 `delta.role`（无 content）；拼接正文取 `choices[0].delta.content`。
- `finish_reason`：流中的内容 chunk 为 `null`；收尾内容 chunk 携带 `"stop"` / `"tool_calls"` / `"length"`（Anthropic 协议的 `end_turn` / `tool_use` / `max_tokens` 分别映射为这三个值）。
- 跨 provider 仅保证 `object` / `choices` / `delta`（及终结 usage chunk 的 `usage`）字段存在；`id` / `created` 等字段**不保证**（Anthropic 协议翻译出的 chunk 没有 `id`）。

**工具调用的流式响应契约**：模型发起工具调用时，调用信息以 `delta.tool_calls` 流式下发（请求侧 `tools` 字段见上文）。形状：

```
data: {"object":"chat.completion.chunk","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"run_shell","arguments":""}}]},"finish_reason":null}]}

data: {"object":"chat.completion.chunk","choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"cmd\":"}}]},"finish_reason":null}]}

data: {"object":"chat.completion.chunk","choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"ls\"}"}}]},"finish_reason":null}]}

data: {"object":"chat.completion.chunk","choices":[{"delta":{},"finish_reason":"tool_calls"}]}
```

首个 chunk 携带 `index` / `id` / `function.name`，后续 chunk 只携带 `index` + `function.arguments` 片段——`arguments` 是**分片的 JSON 字符串**，按 `index` 分组顺序拼接完整后再 `JSON.parse`。同一轮可能有多个工具调用（不同 `index`）。Anthropic 协议模型由服务端把 `tool_use` 块翻译成上述形状，客户端契约一致。

历史侧契约（下一轮请求带着工具结果继续对话时）：`assistant` 轮携带 `tool_calls`（`content` 可为空），其后每个工具结果以一条 `role=tool` 消息携带对应的 `tool_call_id` 与 `content`；服务端对 Anthropic 协议模型会把它们翻译成 `tool_use` / `tool_result` 块，客户端无需感知。

**错误响应**（流开始前返回标准 JSON；流开始后的错误取决于成因——上游自身发出的错误事件会原样透传（Anthropic 协议的错误也会翻译成 OpenAI 形态），而上游连接中断（含 5 分钟超时）时服务端会先向流内注入一条 `data: {"error":{"message":"upstream stream interrupted"}}` 事件再结束响应，客户端应把流内 `error` 事件与"缺少 `[DONE]` 的结束"都视为失败并重试）：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `invalid request body` | JSON 解析失败，或请求体超过 8 MiB 上限 |
| 400 | `messages is required` / `too many messages` / `invalid message role` / `message content is required` / `message content too long` / `total message content too long` / `session_id too long` / `model id too long` / `too many tools` / `tools too large` / `invalid tool definition` | 请求体、消息或 tools 不符合限制 |
| 400 | `image parts are only allowed in user messages` / `too many images` / `image too large` / `images too large in total` / `invalid image_url` / `invalid image data` | 图片输入不符合「图片输入」段的规则（轮次、数量、大小、URL/data URI 形态、magic bytes 与声明类型不一致）。parts 数组形状本身非法（未知 part type、`image_url` 缺 `url`）在 JSON 解析阶段即失败，归 `invalid request body` |
| 400 | `the selected model does not support image input` | 请求携带图片，但所选模型显式声明的 `input_modalities` 不含 `"image"`（换视觉模型或移除图片；先于上游调用，不计费） |
| 400 | `unknown chat model` | `model` 字段不在服务端目录中 |
| 400 | `chat request shape is not supported by the selected model` | 消息历史不满足所选模型的协议约束（仅 Anthropic 协议模型：剔除 system 后历史为空，或首条非 system 消息不是 user 轮） |
| 401 | `missing or invalid authorization header` / `invalid or expired token` | 未携带或无效 JWT（由 `JWTAuth` 中间件统一返回） |
| 403 | `active subscription with access to this app is required` | 订阅或模型权益未满足，按下表的顶层 `reason` 区分 |
| 403 | `model not allowed` | 套餐或模型权益不含所选模型 |
| 404 | `chat is not enabled` | 服务端未配置 `LLM_PROVIDERS_JSON` 且未配置 `DEEPSEEK_API_KEY` |
| 429 | `too many requests` | 触发每 IP 限流桶（10 次/秒，突发 20） |
| 429 | `chat upstream rate limit exceeded` | 上游限流——该 provider 所有可用 key 均被上游限流（冷却中的 key 仍会被取出尝试，返回 429 即最后一次尝试仍被上游 429） |
| 429 | `chat request rejected by a usage limit (rate_limited)` | **本地**业务速率限制（账户/策略/Key 的 RPM 与账户级 TPM）：请求**从未出站**，充值/切换 PAYG 不能绕过 |
| 429 | `chat request rejected by a usage limit (insufficient_capacity)` | **本地**并发上限已满（账户级权益策略上限；`/chat` 以用户 JWT 调用，无 Key 级上限）——正确处理是等待在途流结束 |
| 429 | `chat request rejected by a usage limit (quota_exceeded)` | **本地**额度耗尽（套餐三窗口 / Key 预算耗尽）：请求从未出站 |
| 429 | `chat request rejected by a usage limit (insufficient_balance)` | **本地**余额/支出上限不足（钱包门控）：请求从未出站 |
| 502 | `chat request rejected by upstream` | 上游 4xx（非 429）拒绝请求——重试同样的请求必败，但改写请求后可能成功。此时 `data` 不为 null，携带结构化上游信息：`upstream_status`（真实上游状态码）、`upstream_code`（归一化分类：`context_length_exceeded` 上下文超长 / `content_filter` 内容审核拦截 / `insufficient_balance` 上游余额不足 / `invalid_request` 其他请求问题）、`upstream_message`（脱敏截断后的上游错误消息，约 300 字节） |
| 502 | `chat upstream error` | 上游 5xx 或网络错误（该 provider 所有可用 key 均已尝试） |
| 503 | `chat configuration unavailable` | **服务端配置**不可用：已发布目录里该模型没有可调度路由（例如其路由带着未实现的 `pool_strategy`），或当前权益策略带未实现的 `overage_policy=clamp_if_declared`。请求从未出站、不计费；**不带 `Retry-After`** —— 配置不会自愈，重试没有意义（运营修好目录并重新 publish 后恢复，见 `docs/runbooks/kaya-coding-plan-operations.md`「配置支持集（T7）」） |

**Chat 403 的顶层 `reason`** 适用于 `POST /chat` 和 `GET /chat/models`。HTTP 状态、`code`、`message` 和 `data` 均保持原值。

```json
{"code":403,"data":null,"message":"active subscription with access to this app is required","reason":"entitlement_not_ready"}
```

| reason | 含义 | 客户端处理 |
|---|---|---|
| `subscription_expired` | 订阅或试用已到期 | 提示续费 |
| `subscription_required` | 未开通有效订阅，或套餐不支持当前应用 | 查看套餐和应用权限 |
| `entitlement_not_ready` | 订阅校验通过，但计费账户不可用或无有效非 PAYG 模型权益 | 稍后重试，持续出现时联系支持 |
| `model_not_allowed` | 模型在目录中，但套餐或有效权益不允许使用 | 刷新模型列表，选择有权限的模型 |

旧服务没有 `reason`，或收到未知值时，提示暂时无法访问并刷新订阅信息。仅凭 403 无法判定过期。

**客户端重试指引**：503 `chat configuration unavailable` → **不要重试**（服务端配置问题，重试不会自愈；见 `docs/runbooks/kaya-coding-plan-operations.md`「配置支持集（T7）」）；400 → 修正请求体后再试（不要原样重试）；429 → 指数退避重试（**例外**：`chat request rejected by a usage limit (insufficient_capacity)` 与 `too many concurrent chat streams` 的正确处理是**等待在途流结束**，`(quota_exceeded)` / `(insufficient_balance)` 需要充值或换套餐，原样重试必败）；502 `chat request rejected by upstream` → 按 `data.upstream_code` 分类处理：`context_length_exceeded` → 裁剪会话历史后重试（改写后的请求可能成功）；`insufficient_balance` / `content_filter` / `invalid_request` → 原样重试必败，需引导用户调整；502 `chat upstream error`、流内 `{"error":...}` 事件、缺少 `[DONE]` 的流结束 → 可安全重试（服务端无状态，重试是一次独立的新调用）。

**本地限制与上游 429 的区分**：`chat upstream rate limit exceeded` 指**上游**返回 429（请求已出站）；`chat request rejected by a usage limit (<业务码>)` 指**本地**闸门（业务速率 / 并发 / 额度 / 余额）在准入阶段拒绝，请求**从未出站**、不计费。两者都是 429，客户端都应退避重试，但只有后者需要充值/换套餐/等待在途流结束。`/chat` 保留既有 `{code,data,message}` envelope；业务码出现在 `message` 里（envelope 没有独立的符号码字段）。

**超时与审计**：本接口豁免全局 20s 请求超时（流式回答可能超过）；服务端上游超时上限 15 分钟，订阅门禁的 DB 查询另有 10s 上限。Anthropic 协议模型的输出强制封顶 8192 token（超出时上游以 `finish_reason=length` 截断）；OpenAI 协议模型按目录设计不携带 `max_tokens`（该字段仅发 Anthropic provider），输出长度由上游默认行为决定。单用户并发流式请求上限 8 条，超限返回 429（`too many concurrent chat streams`）——此类 429 的正确处理是**等待在途流结束**，与速率限制 429 的退避重试不同。配置 `CHAT_LOG_PATH` 后，每次请求（成功、失败、客户端中途断开、上游中断）都会在该文件追加一行 JSON 审计日志，含 `user_id`、`app_id`、`session_id`、输入 `messages`、解析后的 `output` 文本、`status`（`ok` / `error` / `disconnected` / `upstream_error`）、上游 4xx 拒绝时的 `upstream_status` / `upstream_code`（与错误响应 `data` 中的分类一致，用于事后统计错误分布）、输入输出字节数（`input_bytes` / `output_bytes`，均为截断前的真实长度）与耗时。所有行的输入都按每条消息 1 KiB 截断（`input_truncated` 标记；2026-10 前仅错误行截断），`output` 封顶 64 KiB（`output_truncated` 标记）。文件以 0o600 权限打开（对话内容属 PII）；`ops/logrotate.conf` 已默认带该文件（`/var/log/yunhou/chat-access.log`）的轮转段——若 `CHAT_LOG_PATH` bind-mount 到其他路径，需同步调整该配置。

**部署注意**：SSE 需要反代放行长连接且不缓冲——参考 `deploy/nginx.conf` 的 `location = /chat`（`proxy_buffering off`、`proxy_read_timeout 360s`）；服务端也会随响应下发 `X-Accel-Buffering: no`。

#### GET /chat/models

模型选择器接口（kaya 用于渲染模型下拉框）。JWT 认证，限流与 `POST /chat` 同桶；同样要求有效订阅。返回**当前用户 Plan 允许**的模型列表（已按 `chat_models` 白名单过滤）：

```json
{
  "code": 0,
  "data": {
    "models": [
      {"id": "deepseek-flash", "display_name": "DeepSeek Flash", "provider": "deepseek", "default": true, "input_modalities": ["text"], "supports_images": false, "supports_tools": true, "supports_thinking": false, "context_tokens": 128000, "max_output_tokens": 8192, "capability_description": "images: no; tools: yes; thinking: no; context: 128000 tokens; max output: 8192 tokens"},
      {"id": "kimi-k3", "display_name": "Kimi K3", "provider": "kimi", "default": false, "input_modalities": ["text", "image"], "supports_images": true, "supports_tools": true, "supports_thinking": true, "context_tokens": 200000, "max_output_tokens": 16384, "capability_description": "images: yes; tools: yes; thinking: yes; context: 200000 tokens; max output: 16384 tokens"}
    ]
  }
}
```

| 字段 | 说明 |
|---|---|
| `id` | 逻辑模型 ID，传给 `POST /chat` 的 `model` 字段 |
| `display_name` | 展示名（目录中为空时回退为 `id`） |
| `provider` | 所属 provider 名（目录中的 key，仅供展示） |
| `default` | 是否为目录默认模型（`POST /chat` 省略 `model` 时使用） |
| `input_modalities` | 模型生效的输入模态（`["text"]` 或 `["text","image"]`）；目录未配置时按 `["text","image"]` 透出（缺省放行）。picker 据此决定是否允许发图——不含 `"image"` 的模型带图调用会被 400 拒绝 |
| `supports_images` | **能否承载图片输入**：模型声明接受图片 **且** 有一条已发布部署（路由能力清单覆盖 `image`、协议适配层承载图片）。这是**派发判定**，不是声明复读 |
| `supports_tools` | **能否承载带工具的请求**：模型条目声明支持工具 **且** 有一条已发布部署（路由能力清单覆盖 `tools`、协议适配层承载工具）。这是**派发判定**，不是声明复读 |
| `supports_thinking` | **能否承载带推理的请求**：模型条目声明支持推理 **且** 有一条已发布部署（路由能力清单覆盖 `reasoning`、协议适配层承载推理）。这是**派发判定**，不是声明复读 |
| `context_tokens` | 上下文硬上限（目录条目上的准入强制值） |
| `max_output_tokens` | 输出硬上限（目录条目上的准入强制值；实际输出上限 = min(客户端声明, 该值)） |
| `capability_description` | 同一组结论的人话版本（给人看；机器读上面的字段） |

**能力字段的口径（T9）**：它们是**模型声明 ∧ 已发布路由能力 ∧ 协议适配层
能力**的三方交集，不是模型条目的自我声明复读。因此：

- 一个只有 `openai_responses` 部署的模型 `supports_images` 恒为 `false`
  （该协议的适配层不承载图片）—— 绝不会声明超过入口能力；
- 路由的 `capabilities` 清单收窄（存量非空清单常常不含 `image`）时，
  带图请求会在**准入前**被 400 拒绝，模型也就不会被声明成能收图；
- `GET /v1/models` 保持**原生基本形状**（OpenAI `object=list`），**不带**
  这些能力字段 —— 标准协议面不扩展。

错误：401（未携带/无效 JWT）、403（见上方 Chat 403 的顶层 `reason`）、404（chat 未启用，同 `POST /chat`）、503（目录冷启动无已验证快照，`Retry-After: 5`）。

#### 运营侧：多模型目录配置（LLM_PROVIDERS_JSON）

`LLM_PROVIDERS_JSON` 是一个 JSON 对象（设置后**优先于** `DEEPSEEK_*`；未设置时用 `DEEPSEEK_*` 合成单模型目录，老部署零改动）。结构：

```json
{
  "default_model": "deepseek-flash",
  "providers": {
    "<provider名>": {
      "protocol": "openai | anthropic",
      "base_url": "https://...",
      "api_keys": ["sk-a", "sk-b"],
      "headers": {"可选": "每个请求附加的静态头"}
    }
  },
  "models": {
    "<逻辑模型ID>": {
      "provider": "<provider名>",
      "upstream_model": "<上游真实模型名>",
      "display_name": "展示名",
      "input_price_per_mtok": 2,
      "output_price_per_mtok": 8,
      "max_tokens": 16384,
      "input_modalities": ["text", "image"]
    }
  }
}
```

- 价格为**每百万 token 的人民币元数**（成本核算用，可为 0）；`max_tokens` 仅 Anthropic 协议需要（缺省 8192）。多模型目录必须显式指定 `default_model`；单模型目录可省略（自动取唯一模型）。
- **输入模态（缺省放行）**：模型条目的 `input_modalities` 声明接受的输入类型（`POST /chat` 的图片规则与限额见「Chat 接口」章节）。**缺省/不配置 = 放行图片**（等效 `["text","image"]`）；要关闭视觉须显式声明 `["text"]`——显式声明不含 `"image"` 的模型收到带图请求一律 400 `the selected model does not support image input`（先于上游调用）。未声明模型的上游若实际无视觉能力，带图请求会在上游报错（400→502），属预期暴露。`GET /chat/models` 会透出该字段（空值归一为 `["text","image"]`）供 picker 判定。
- **`DEEPSEEK_*` 合成的单模型目录（LegacyCatalog）在代码里钉死 `["text"]`**（DeepSeek 上游无视觉模型，放开只会在上游 400→502）——要支持图片须迁移到 `LLM_PROVIDERS_JSON` 目录（未声明即缺省放行，或显式点亮 `"image"`）。
- JSON 在启动时解析并强校验（未知字段、空 api_keys、模型引用不存在的 provider、非法 base_url 等均**启动即失败**），改配置需重启生效。
- **Key 池**：每个 provider 的 `api_keys` 组成轮询池；某 key 收到 429/5xx 后冷却 60s；池内 ≥2 个可用 key 时，单个 key 的临时失败会**透明换 key 重试一次**。全部 key 冷却中对客户端返回 429 `chat upstream rate limit exceeded`。
- **计量**：每次请求结束后写入 `llm_usage_events` 表（user/app/模型/token 数/成本，迁移 022）；聚合查询走内部接口 `GET /admin/stats/llm-usage`（详见「管理接口」章节的正式文档），按模型分组返回 token 与成本合计。上游不返回 usage 的 provider 记为 0 token（行仍会写入）。
- **按 Plan 限制可用模型**：`plans.chat_models` 列为白名单（NULL/空 = 放开全部目录模型）。示例：`UPDATE plans SET chat_models = '{deepseek-flash,kimi-k3}' WHERE id = 'monthly';`
- **网关部署（`INFERENCE_KAYA_CHAT_GATEWAY=1`）的模态不在 env 里配**：缺省即放行图片；要关闭某模型的视觉，用 `PATCH /admin/models/:id` 的 `input_modalities` 字段（需 `models:manage` 权限）设为 `["text"]` 后 `POST /admin/catalog/publish` 发布目录版本生效；`/chat/models` 与 `/chat` 的视觉门控都读已发布快照，空值按缺省放行（`["text","image"]`）。**协议约束：`openai_responses` 协议的部署不接受图片**——该协议在能力路由层被**跳过**（带图请求不会落到它身上，绝不静默丢弃图片），视觉模型只能部署在 `openai_chat` / `anthropic_messages` 协议的部署上；若某模型的**全部**部署都是 `openai_responses`，带图请求在准入前被明确 400（零预占、零派发）。

---

### App 接口

App 相关接口分散在三种鉴权风格下，BFF 接入时务必看清楚：

| 路径 | 鉴权 | 用途 |
|------|------|------|
| `GET /apps/:id/plans` | **无需鉴权**（公共） | 营销页拉取 Plan 目录 |
| `GET /apps/:id/provider-token/:channel` | **`X-App-ID` + `X-App-Secret`**（内部服务） | BFF 拉取 PayPal 凭据再调用上游 |
| `POST /apps/:id/quote` | **JWT Bearer**（终端用户） | 给定 (app, plan) 给出下单报价 |

> 同样的 `X-App-ID` + `X-App-Secret` 头对适用于所有 `/admin/*` 路由（plan 管理 + app 管理 + rotate-secret）。详见下文 §"内部服务鉴权"。
>
> **按 App 隔离（安全边界）**：通过 `InternalAppAuth` 后，调用方只能操作**自己**的 app——`GET /apps` 只返回调用方自身这一条；`GET /apps/:id`、`PATCH /admin/apps/:id`、`POST /admin/apps/:id/rotate-secret`、`GET /apps/:id/provider-token/:channel` 的 `:id` 必须等于 `X-App-ID`，否则 403。plan 管理接口（`POST/PATCH/DELETE /admin/plans*`）只允许操作 `apps` 数组全部等于调用方 app_id 的 plan。任何响应里的 `config` 都会对 provider 密钥字段（`paypal.client_secret`、`oauth_providers.*` 的 secret、`wechat_pay.api_v3_key`）做脱敏（返回 `"***"`）。

#### apps.config JSONB 结构

`apps.config` 是 JSONB 列，下游 schema 演进不会触发 DB migration。本节给出当前形态；新增可选 provider 块时，旧配置行缺该字段即视为"未配置"，无需回填。

```json
{
  "brand": { "name": "云店" },
  "payment_providers": {
    "paypal": {
      "client_id": "...",
      "client_secret": "...",
      "webhook_id": "W-...",
      "mode": "live",
      "plans": {
        "monthly-usd": {
          "plan_id": "P-MONTHLY-USD-7D",
          "trial_days": 7,
          "billing_cycle_days": 30
        }
      }
    }
  }
}
```

要点：

- `paypal.plans` 是 `plan_id -> 配置对象` 的 map；`plan_id` 与业务 `plans.id` 同名（运营侧负责对齐）。
- `trial_days` 仍会被解析，供 provider 配置兼容与 `PublicPlan.cycle` 核对使用，但已废弃为业务试用期来源；`POST /apps/:id/quote` 只读取 `plan.trial_days`。`billing_cycle_days` 仅描述 PayPal 上游周期，缺省时回退到 `plans.interval_days`。
- `brand.name` 缺省回退到 `apps.name`，对应 PayPal `application_context.brand_name`。
- `apps.config` 中 PayPal 段当前 schema 是嵌套对象形：`{ plan_id, trial_days, billing_cycle_days }`。配置行若缺少 `payment_providers.paypal.plans` 或对应 plan_id 的条目，catalog 的 `provider_ids` 为空且 `cycle` 为 `null`；quote 的币种、试用期和账单周期仍分别来自 `plan.currency`、`plan.trial_days`、`plan.interval_days`。

**字段校验**（`POST /admin/apps` 与 `PATCH /admin/apps/:id` 时执行；违反会得到 400 + 具体字段 message）：

- `payment_providers.paypal`：`client_id` / `client_secret` / `webhook_id` 必填；`mode` 必须 `live` 或 `sandbox`
- `oauth_providers.github`：`client_id` / `client_secret` 必填；`callback_urls` 必须非空且全部为 `https://`，或 `http://localhost` / `http://127.0.0.1` / `http://[::1]`（含 `::ffff:127.0.0.1` 映射形式）；不允许重复项
- `oauth_providers.wechat`：`app_id` 必须匹配正则 `^wx[0-9a-fA-F]{16}$`（`wx` 前缀严格小写，16 位十六进制区分大小写）；`app_secret` 必须恰好 32 字符；`callback_urls` 校验规则与 GitHub 一致（`https://` 或 loopback，不允许重复项）
- 整个 `config` 在保存前会被 canonicalize（按 struct 字段顺序重写），所以 PATCH 后 JSONB 字节布局可能与入参不完全一致——语义不变但 byte-equal diff 会失真。运营侧如果做"配置变更审计"应比对语义而非字节

#### GET /apps

查看**调用方自己**的应用（按 App 隔离：列表永远只含 `X-App-ID` 对应的那一条；config 中的 provider 密钥字段已脱敏为 `"***"`）。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "app_id": "yundian",
      "name": "云店",
      "description": "电商应用",
      "config": {},
      "is_active": true,
      "created_at": "2026-01-01T00:00:00Z",
      "updated_at": "2026-01-01T00:00:00Z"
    }
  ]
}
```

#### GET /apps/:id

查看指定应用详情。`:id` 必须等于 `X-App-ID`（只能读自己），否则 403；config 中的 provider 密钥字段已脱敏为 `"***"`。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "app_id": "yundian",
    "name": "云店",
    "description": "电商应用",
    "config": {},
    "is_active": true,
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-01-01T00:00:00Z"
  }
}
```

**响应（404）**：
```json
{"code": 404, "message": "app not found"}
```

#### GET /apps/:id/provider-token/:channel

为 BFF 拉取 PayPal 上游凭据，避免敏感凭据下沉到消费方代码。**鉴权为 `X-App-ID` + `X-App-Secret` 内部服务头对**——BFF 后端用其内部服务身份调用，绝不下发给终端用户；`X-App-Secret` 是每个 app 创建时一次性返回的 64 位十六进制串，仅 bcrypt 哈希存库，丢失后必须通过 `POST /admin/apps/:id/rotate-secret` 重新生成。

**路径参数**：

| 字段 | 必填 | 说明 |
|------|------|------|
| `id` | 是 | App ID |
| `channel` | 是 | `paypal` |

**响应（200）**—— PayPal：
```json
{
  "code": 0,
  "data": {
    "channel": "paypal",
    "access_token": "A21AAG.xxx",
    "expires_in": 3600
  }
}
```

行为说明：

- yunhou-users 真正去 PayPal OAuth `client_credentials` 接口拿 access token，并在进程内缓存 `expires_in − 60s`（即 PayPal 实际返回的剩余有效期减去 60 秒安全余量；典型 ~9 小时；若上游返回的 `expires_in` 异常小，最短回退到 30 秒；若异常大则封顶 1 小时，防止代理重放把 token 钉死数天）。并发去重（同一 `client_id` 同时只有一次上游调用）；单 Yunhou 实例维度缓存，多实例各自刷新（PayPal 的 `client_credentials` 对相同凭据幂等）。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `unsupported channel` | `channel` 不是 `paypal` |
| 400 | `provider not configured for app` | App 未配置 PayPal provider 块 |
| 403 | `app is disabled` | App 已停用 |
| 404 | `app not found` | App 不存在 |
| 500 | `provider token service unavailable` | 服务依赖未注入（理论上不会发生；防御性兜底） |
| 502 | `provider upstream error` | PayPal OAuth 调用失败（网络、认证、配额） |

#### POST /apps/:id/quote

下单前的"取报价"接口。BFF 拿到 `data` 后直接把 `provider_data` 透传给 PayPal 创建 checkout session；`sub_expires_at` 是 yunhou-users 在 webhook 确认订阅时填进 `subscriptions.expires_at` 的值。**鉴权为 JWT Bearer**（终端用户身份触发；调用方必须先完成 GitHub 或 WeChat OAuth 登录并拿到 Yunhou JWT），handler 读 JWT 上下文中的 `user_id`。**注意**：当前**不强制 `subscription.has_access` gating**——任何已登录用户都可以对包含目标 app 的 Plan 发起 quote，前端必须自己根据 `subscription.has_access` 决定是否展示下单按钮。

**路径参数**：`id` 是 App ID。

**请求体**：
```json
{ "plan_id": "monthly-usd" }
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `plan_id` | 是 | 计划 ID。必须是该 App 所属的 Plan（`plan.apps` 包含 `app_id`） |

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "plan_id": "monthly-usd",
    "amount": 4.99,
    "currency": "USD",
    "sub_expires_at": "2026-08-04T00:00:00Z",
    "cycle_config": {
      "trial_days": 7,
      "billing_cycle_days": 30,
      "base": "now + trial + cycle"
    },
    "provider_data": {
      "paypal": {
        "plan_id": "P-MONTHLY-USD-7D",
        "application_context": {
          "brand_name": "云店",
          "shipping_preference": "NO_SHIPPING",
          "user_action": "SUBSCRIBE_NOW"
        }
      }
    }
  }
}
```

**响应字段**：

| 字段 | 说明 |
|------|------|
| `amount` | 透传 `plans.price` |
| `currency` | 来自 `plan.currency`（`CNY` / `USD` / `EUR`），不再硬编码，也不接受 caller 覆盖 |
| `sub_expires_at` | **服务端计算**：`now + plan.trial_days + plan.interval_days`（服务器时间，见 `internal/service/quote.go`）。BFF 在创建 PayPal checkout 时将其写入 `metadata.sub_expires_at`；PayPal 自己的 renewal webhook 会通过 `resource.billing_info.next_billing_time` 回传，yunhou 不参与续费的周期计算。注意：`sub_expires_at` 在 channel webhook 路径上由 **BFF 嵌入 → channel 回传 → yunhou 信任并写入**，yunhou-users 不二次推导 webhook payload 里的值。注：yunhou-users webhook / Confirm 路径在 webhook payload / BFF 入参均不含 `sub_expires_at` 时，会回退到 `plan.interval_days`（`time.Now() + interval_days*24h`）作为 contract 兜底。PayPal 续费路径是例外——`next_billing_time` 缺失会被审计并拒绝延期，`sub_expires_at` 不参与。 |
| `cycle_config.base` | 恒为 `"now + trial + cycle"`，给审计/排查时一眼看出计算方式 |
| `provider_data` | 每个已配置的渠道一段 payload；BFF 创建 checkout 时按需透传给对应渠道 SDK |

**Cycle 解析规则**：`cycle_config.trial_days` 来自 `plan.trial_days`，`cycle_config.billing_cycle_days` 来自 `plan.interval_days`；不再读取 `apps.config.payment_providers.paypal.plans[plan_id].trial_days`，且 `plan.trial_days == 0` 时不做 fallback。`sub_expires_at` 按这两个 Plan 字段计算。PayPal 的 provider 配置仍负责提供上游 `plan_id`，运营侧必须确保该 product 的实际周期与 Plan 一致，否则报价跟实际结算对不上。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid request body` | 请求体缺失或字段类型错误 |
| 400 | `plan is inactive` | Plan 已停用 |
| 400 | `plan does not include this app` | `plan.apps` 不包含该 `app_id` |
| 403 | `app is disabled` | App 已停用 |
| 404 | `plan not found` | `plan_id` 不存在 |
| 404 | `app not found` | App 不存在 |
| 500 | `failed to compute quote` | 服务端异常（DB 或 `apps.config` JSON 解析失败） |

---

### 管理接口

管理接口需要 `X-App-ID` + `X-App-Secret` 头（内部服务调用；详见下文 §"内部服务鉴权"）。

#### GET /admin/plans

查看所有 Plan。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "monthly",
      "name": "按月订阅",
      "price": 19.9,
      "interval_days": 30,
      "apps": ["yundian", "yundash"],
      "is_active": true,
      "is_listed": true,
      "accepting_new_subscriptions": true,
      "currency": "CNY",
      "trial_days": 0,
      "description": "按月订阅 ¥19.9，自动续费，可随时取消",
      "display_order": 10,
      "updated_at": "2026-07-24T08:30:00Z",
      "created_at": "2026-01-01T00:00:00Z"
    },
    {
      "id": "quarterly",
      "name": "按季订阅",
      "price": 79.9,
      "interval_days": 90,
      "apps": ["yundian", "yundash"],
      "is_active": false,
      "is_listed": false,
      "accepting_new_subscriptions": false,
      "currency": "CNY",
      "trial_days": 0,
      "description": "按季订阅 ¥79.9（已下线）",
      "display_order": 20,
      "updated_at": "2026-07-24T08:30:00Z",
      "created_at": "2026-01-01T00:00:00Z"
    }
  ]
}
```

`is_default` 字段已随 Phase 2（迁移 014）从 `plans` 表中移除，管理端读写响应都不再返回；如 BFF 因历史数据继续携带该字段，POST/PATCH 仍会以 400 显式拒绝，便于故障排查。`updated_at` 为只读字段，由数据库 trigger 在每次 UPDATE 时维护。

#### GET /admin/plans/:id

查询单个 Plan 详情。需要 `X-App-ID` + `X-App-Secret`。响应结构与 `GET /admin/plans` 数组元素一致（含全部管理字段）。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "monthly",
    "name": "按月订阅",
    "price": 19.9,
    "interval_days": 30,
    "apps": ["yundian", "yundash"],
    "is_active": true,
    "is_listed": true,
    "accepting_new_subscriptions": true,
    "currency": "CNY",
    "trial_days": 0,
    "description": "按月订阅 ¥19.9，自动续费，可随时取消",
    "display_order": 10,
    "updated_at": "2026-07-24T08:30:00Z",
    "created_at": "2026-01-01T00:00:00Z"
  }
}
```

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 404 | `plan not found` | Plan ID 不存在 |

#### POST /admin/plans

创建 Plan。

**请求体**：
```json
{
  "id": "quarterly-usd",
  "name": "按季订阅（USD）",
  "price": 11.99,
  "interval_days": 90,
  "apps": ["yundian", "yundash"],
  "is_active": true,
  "is_listed": true,
  "accepting_new_subscriptions": true,
  "currency": "USD",
  "trial_days": 7,
  "description": "按季订阅，含 7 天试用",
  "display_order": 25
}
```

| 字段 | 必填 | 校验 |
|------|------|------|
| `id` | 是 | Plan 唯一标识 |
| `name` | 是 | Plan 显示名称 |
| `price` | 否 | 价格，默认 0；必须 `>= 0` |
| `interval_days` | 否 | 订阅周期（天），默认 0（永久）；必须 `>= 0` |
| `apps` | 否 | 可访问的 App 列表，默认空；每项必须是存在且启用的 App，否则返回 400 `ErrInvalidAppID` |
| `is_active` | 否 | 是否启用，默认 `true` |
| `is_listed` | 否 | 是否出现在商业目录，默认 `true` |
| `accepting_new_subscriptions` | 否 | 是否允许创建新订阅/订单，默认 `true` |
| `currency` | 否 | 默认 `CNY`；只能是 `CNY` / `USD` / `EUR` |
| `trial_days` | 否 | 试用天数，默认 0；必须 `>= 0` |
| `description` | 否 | 可空的营销文案 |
| `display_order` | 否 | 目录排序值，默认 0；数值越小越靠前 |
| `is_default` | 禁止 | 已废弃；只要请求体包含该字段就返回 400 |

`updated_at` 不接受 caller 输入；它由数据库默认值和 UPDATE trigger 管理。

**响应（201）**：
```json
{
  "code": 0,
  "data": {
    "id": "quarterly-usd",
    "name": "按季订阅（USD）",
    "price": 11.99,
    "interval_days": 90,
    "apps": ["yundian", "yundash"],
    "is_active": true,
    "is_listed": true,
    "accepting_new_subscriptions": true,
    "currency": "USD",
    "trial_days": 7,
    "description": "按季订阅，含 7 天试用",
    "display_order": 25,
    "updated_at": "2026-07-24T08:30:00Z",
    "created_at": "2026-07-24T08:30:00Z"
  }
}
```

**响应（400）**—— 字段不合法：
```json
{"code": 400, "message": "price must be non-negative"}
{"code": 400, "message": "interval_days must be non-negative"}
{"code": 400, "message": "trial_days must be non-negative"}
{"code": 400, "message": "currency must be one of CNY/USD/EUR"}
{"code": 400, "message": "is_default is no longer supported; use plan selection logic in BFF"}
{"code": 400, "message": "plan apps contains unknown or inactive app_id: missing-app"}
```

#### PATCH /admin/plans/:id

更新 Plan。所有字段均为可选，仅更新提供的字段。

**请求体**：
```json
{
  "name": "新名称",
  "price": 39.9,
  "interval_days": 30,
  "apps": ["yundian", "yundash", "yundown"],
  "is_active": true,
  "is_listed": true,
  "accepting_new_subscriptions": false,
  "currency": "CNY",
  "trial_days": 0,
  "description": "仅保留已有订阅续费",
  "display_order": 20
}
```

| 字段 | 必填 | 校验 |
|------|------|------|
| `name` | 否 | 显示名称 |
| `price` | 否 | 必须 `>= 0` |
| `interval_days` | 否 | 必须 `>= 0` |
| `apps` | 否 | 可访问的 App 列表（数组；传 `[]` 清空）；每项必须存在且启用 |
| `is_active` | 否 | 启用状态 |
| `is_listed` | 否 | 目录可见性 |
| `accepting_new_subscriptions` | 否 | 是否接受新订阅/订单；设为 `false` 不影响既有订阅续费 |
| `currency` | 否 | 只能是 `CNY` / `USD` / `EUR` |
| `trial_days` | 否 | 必须 `>= 0` |
| `description` | 否 | 营销文案 |
| `display_order` | 否 | 目录排序值 |
| `is_default` | 禁止 | 已废弃；只要请求体包含该字段就返回 400 |

`updated_at` 为只读、DB 管理字段，PATCH 成功后由 trigger 自动刷新。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "quarterly",
    "name": "新名称",
    "price": 39.9,
    "interval_days": 30,
    "apps": ["yundian", "yundash", "yundown"],
    "is_active": true,
    "is_listed": true,
    "accepting_new_subscriptions": false,
    "currency": "CNY",
    "trial_days": 0,
    "description": "仅保留已有订阅续费",
    "display_order": 20,
    "updated_at": "2026-07-24T09:00:00Z",
    "created_at": "2026-06-23T08:30:00Z"
  }
}
```

**响应（400）**—— 与创建接口执行相同的非负数、币种、App ID 和 `is_default` 校验。

#### DELETE /admin/plans/:id

删除 Plan。若 Plan 仍被任何订阅引用，数据库外键约束触发，返回 409。

**响应（200）**：
```json
{"code": 0, "message": "deleted"}
```

**响应（409）**—— Plan 仍被订阅引用：
```json
{"code": 409, "message": "plan is in use by existing subscriptions"}
```

#### POST /admin/apps

创建 App。

**请求体**：
```json
{
  "app_id": "yundash",
  "name": "云dash",
  "description": "Dashboard 应用"
}
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `app_id` | 是 | App 唯一标识 |
| `name` | 是 | App 显示名称 |
| `description` | 否 | App 描述 |

**响应（201）**：
```json
{
  "code": 0,
  "data": {
    "app": {
      "app_id": "yundash",
      "name": "云dash",
      "description": "Dashboard 应用",
      "config": null,
      "is_active": true,
      "created_at": "2026-01-01T00:00:00Z",
      "updated_at": "2026-01-01T00:00:00Z"
    },
    "secret": "a3f9...64-hex-chars..."
  }
}
```

> 如果请求体未传 `config`，POST 响应里 `data.app.config` 为 `null`（handler 返回的是 in-memory 入参对象，未读 DB 默认值）；如果传了 `config`，则返回 canonicalize 后的值。`GET /admin/apps/:id` 读取时若 DB 列实际为 NULL，会回填为 `{}`。
>
> `data.secret` 是 64 位十六进制随机串，**仅本次响应返回**——服务端只存 bcrypt 哈希，无法再次读出。客户端必须立即把 `secret` 配置到 BFF 环境变量里，下一次 admin 调用时携带 `X-App-Secret` 头才能通过 `InternalAppAuth`。丢失后只能走 `POST /admin/apps/:id/rotate-secret` 重新生成。

#### PATCH /admin/apps/:id

更新 App。所有字段均为可选；`name` 不可为空。**不能通过此接口改 `secret`——secret 走专用 rotation endpoint。** `:id` 必须等于 `X-App-ID`（只能改自己），否则 403；响应中的 config 密钥字段脱敏为 `"***"`。

**请求体**：
```json
{
  "name": "新名称",
  "description": "新描述",
  "is_active": false
}
```

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "app_id": "yundash",
    "name": "新名称",
    "description": "新描述",
    "config": {},
    "is_active": false,
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-06-23T08:30:00Z"
  }
}
```

**响应（404）**：
```json
{"code": 404, "message": "app not found"}
```

**响应（400）**—— name 为空：
```json
{"code": 400, "message": "name must not be empty"}
```

#### POST /admin/apps/:id/rotate-secret

轮换 App 的内部服务密钥。**调用前必须先用现有 secret 通过 `InternalAppAuth` 才能进入此 endpoint**（admin group 上的 middleware 校验），且 `:id` 必须等于 `X-App-ID`（只能轮换自己），否则 403。轮换后旧 secret 立即失效，下次 admin 调用必须改用新返回的 secret。

**路径参数**：

| 字段 | 必填 | 说明 |
|------|------|------|
| `id` | 是 | App ID |

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "secret": "b7e2...新的 64 位十六进制串..."
  }
}
```

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 401 | `missing X-App-Secret header` | 调用方没带 secret |
| 401 | `invalid app_secret` | 旧 secret 错误 |
| 404 | `app not found` | app_id 不存在 |

**轮换后必做**：

1. 把新 `secret` 写入 BFF 环境变量（替换旧值）
2. BFF 重启 / 热加载，从下一次请求开始带新 `X-App-Secret`
3. 旧 secret 立即失效，中间没有 grace period

如果怀疑旧 secret 泄漏（例如 BFF 容器镜像被 pull 过），立即 rotate 即可，无需改 `app_id`。

#### GET /admin/stats/active

活跃用户统计（DAU/WAU/MAU），基于 `usage_events` 心跳表。按 `occurred_at` 在请求 `tz` 对应的时区归日，与 `/admin/stats/new-users` 使用同一日界口径。

| 参数 | 必填 | 说明 |
|---|---|---|
| `date` | 否 | 基准日 YYYY-MM-DD，默认 `tz` 对应时区的今天 |
| `granularity` | 否 | `day`（默认，当天 DAU）/ `week`（`[date-6, date]` 共 7 天 WAU）/ `month`（`[date-29, date]` 共 30 天 MAU） |
| `group_by` | 否 | `platform` / `app_version`，按维度拆分；`total` 为各组之和（同一用户跨平台会重复计入，与未分组口径不同） |
| `tz` | 否 | IANA 时区名，缺省或空值使用 `Asia/Shanghai`；非法值及 `Local` 返回 400 |

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "date": "2026-09-04", "from": "2026-08-30", "to": "2026-09-04",
    "granularity": "week", "group_by": "platform", "total": 8,
    "groups": [{"group": "macos", "users": 5}, {"group": "windows", "users": 3}]
  }
}
```

#### GET /admin/stats/usage-duration

使用时长统计（应用存活时长口径，非交互活跃）。`from` / `to` 必填（闭区间，跨度 ≤366 天），`granularity` = `day`（默认）/ `month`，`group_by` 可选。按 `occurred_at` 在 `tz` 对应时区归入每日/每月，时区参数规则同 `/admin/stats/active`。

**响应（200）**：

```json
{
  "code": 0,
  "data": [
    {"period": "2026-09-04", "total_seconds": 900, "active_users": 2, "per_user_seconds": 450}
  ]
}
```

`period` 在 `day` 粒度下为 YYYY-MM-DD，`month` 粒度下为 YYYY-MM；`per_user_seconds = total_seconds / active_users`。

#### GET /admin/stats/new-users

新增用户统计，直查 `users.created_at`，按 `tz` 对应时区归日（默认 `Asia/Shanghai`）。`from` / `to` 必填（闭区间），时区参数规则同 `/admin/stats/active`。

**响应（200）**：

```json
{"code": 0, "data": [{"date": "2026-09-04", "users": 5}]}
```

#### GET /admin/stats/llm-usage

LLM token 计量聚合，基于 `llm_usage_events` 表（每次 `/chat` 上游调用落一行，见「Chat 接口」章节的计量说明），按**逻辑模型**分组跨全部用户/全部 app 合计。InternalAppAuth 鉴权（同其他 `/admin/*`）。

| 参数 | 必填 | 说明 |
|---|---|---|
| `from` | 是 | 起始日期 YYYY-MM-DD（服务器时区，闭区间） |
| `to` | 是 | 截止日期 YYYY-MM-DD，必须 ≥ `from` |

参数缺失或非法返回 400，message 为 `invalid usage stats parameter: …`（带具体原因）。

**响应（200）**：`data` 为裸数组（无聚合时返回 `[]`）：

```json
{
  "code": 0,
  "data": [
    {"model": "deepseek-flash", "requests": 3, "input_tokens": 1000, "output_tokens": 200, "cost_micros": 3600}
  ]
}
```

| 字段 | 说明 |
|---|---|
| `model` | 逻辑模型 ID（客户端在 `POST /chat` 的 `model` 字段所选的目录 id） |
| `requests` | 区间内的上游调用次数（含 `disconnected` / `upstream_error` 的异常终止行） |
| `input_tokens` / `output_tokens` | 区间输入/输出 token 合计 |
| `cost_micros` | 区间成本合计，**单位微元（1e-6 CNY）**——`cost_micros ÷ 1000000` 即为人民币元数 |

以上统计接口的参数错误均返回 400（message 带具体原因），日期格式为 YYYY-MM-DD，`granularity` / `group_by` 为白名单枚举。

---

### 模型路由部分更新（`PATCH /admin/routes/:route_id`）

需要同一 app 的人员 JWT 与内部服务凭据，角色具备 `models:manage`。
只覆盖请求中提供的字段（`priority`、`weight`、`capabilities`、
`pool_strategy`、`enabled`）；省略或 `null` 保持原值，显式 `0`、`false`、`[]`
不被忽略，仍须通过字段校验（如 `weight>0`）。`capabilities=[]` 表示不收窄
能力；模型和部署不可通过此端点改绑。

`updated_at` 必须使用读取路由所得的非零版本，完整保留时间精度；
`reason` 必须非空且不能只有空白。缺失/零版本为 400，过期版本为 409，
失败不改路由和审计。成功返回完整路由及新版本，目录发布后才影响新请求。

```json
{"weight":5,"updated_at":"2026-11-09T08:00:00.123456Z","reason":"调整候选排序"}
```

运营授权的 `POST /admin/operators` 同样要求非空 `reason`、有效 UUID
`user_id` 和受支持的 `role`；非法输入在授权或审计写入前以 400 拒绝。

### 结算证据更正（`POST /admin/model-requests/:id/corrections`）

需要同一 app 的人员 JWT、内部服务凭据及 `billing:adjust` 权限（现有角色中
仅 admin 具备，operator / auditor 不具备）。只更正已结算请求，不替代付款、
充值、退款或人工账户补偿。

```json
{
  "attempt_id": "9df8fb9a-2175-46df-8736-899f3d6b7077",
  "buckets": {
    "input_tokens": 70,
    "cache_read_tokens": 0,
    "cache_write_tokens": 0,
    "output_tokens": 20,
    "reasoning_tokens": 5
  },
  "extras": {},
  "evidence_ref": "provider-report:123",
  "reason": "核验供应商用量报告",
  "idempotency_key": "correction-report-123"
}
```

`attempt_id` 必须属于该请求，且已有该请求的结算用量记录；同请求中未结算的重试
attempt 也拒绝。四个计费 token 桶必须全部显式提供（含零），
且已归一化为互不重叠的输入、缓存读、缓存写、输出；可选 reasoning 必须
非负且不超过 output，包含在 output 内，不再额外相加。禁止负数、小数、
溢出、未知字段或调用方指定金额。`extras` 必须显式覆盖请求历史价格中的
所有计价维度及准入声明的维度，含零；未知维度即使为零也拒绝。实际证据
可超过原预占上界，不能截断为预占值。

`evidence_ref` 是运营核验后的证据定位引用，不应放入提示词、响应正文或
访问凭据；`reason` 和 `idempotency_key` 必须非空。此入口信任有权限的人员
提交的证据，不自动向供应商拉取或验证报告。服务端只按该请求固定的历史
价格计价，新目录价格不影响旧请求；原计费单位、钱包币种不能由调用方改写。

成功 201：

```json
{"code":0,"data":{"request_id":"<uuid>","amount_micros":"110","unit":"microcredit","currency":"","source":"reported"}}
```

钱包返回 `unit:"micromoney"` 及原钱包币种。金额使用十进制字符串。非法证据
为 400，权限不足为 403，不属于请求或没有结算用量的 attempt、无实际更正均为
400；请求未结算或重复幂等键为 409；不存在的请求为 404。历史钱包调整及配对
账本不一致时以 409 拒绝继续更正，等待核对。失败不产生部分更正。

金额、reported usage revision、TPM、核对任务、幂等收据和
`settlement.correct` 人员审计在同一事务提交。金额不变但 token 或用量来源
变化仍可更正，不生成零额财务分录；TPM 保持原结算时间，不重新制造当前分钟
消费。钱包按原冻结的 bonus-first 组成追加各来源净差额分录，原 charge /
consume / hold 不改写；不更改套餐窗口或 Key 金额预算。钱包月消费归入原结算
月份，次月补偿会修订历史月消费，不释放无关的本月消费额度。

### 目录发布与上游探测（`/admin/catalog/publish`、`/admin/deployments/:id/probe`）

模型目录的**发布预演**与**上游连通性探测**是同一组运营面：预演给出「这次
发布会让什么生效、上游通不通、有哪些可判定的问题」，探测给出「这一条部署
的上游现在通不通」。两者都**只读**：零写库、零审计事件。

#### POST /admin/catalog/publish?dry_run=1

`?reason=` 必填（审计）；`?dry_run=1` 是**预演**（不带 `dry_run` 就是正式
发布，正式发布**不跑任何探测**、**不引入网络依赖**）。

预演与正式发布**共用同一套抽取与校验、同一事务快照**，差别只有「写不写库」。
草稿里**不支持**的配置（不在支持集的 `pool_strategy`、词表外的路由
`capabilities`）由**发布闸**拒绝：预演与正式发布给出**同一个错误**（点名
对象 ID 与替代配置），因此它出现在错误里而**不是** 200 报告里。

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "would_publish": {
      "next_revision": 7, "models": 3, "providers": 2, "deployments": 4,
      "active_deployments": 1, "routes": 3,
      "disabled_providers": 1, "deployments_behind_disabled_providers": 2
    },
    "probes": [
      {"deployment_id": "…", "ok": true, "status": 200, "latency_ms": 42,
       "credential_state": "decrypted", "probe_method": "connectivity",
       "probe_outcome": "verified", "probe_supported": true,
       "inference_verified": false,
       "description": "the connectivity probe succeeded — this is NOT an inference (inference_verified=false)"}
    ],
    "issues": [
      {"code": "provider_disabled", "severity": "blocker", "subject": "…", "message": "provider zhipu is disabled: its deployments will not carry traffic and are not probed"},
      {"code": "probe_unsupported", "severity": "hint", "subject": "…", "message": "the vendor does not expose a model-list endpoint for deployment …: this probe method cannot confirm connectivity — it is NOT evidence of an unhealthy model (a base_url missing a path segment yields the same 404)"}
    ],
    "summary": {
      "probes_total": 1, "probes_ok": 0, "probes_failed": 0,
      "probes_unsupported": 1, "probes_unconfirmed": 0,
      "blockers": 1, "hints": 1, "all_probes_ok": false,
      "account_inventory_checked": true
    }
  }
}
```

| 字段 | 说明 |
|---|---|
| `would_publish.active_deployments` | **真正会承接流量**的部署数（部署 active **且**其 provider 未停用）。停用 provider 背后的部署**不算**，也**不**被探测 |
| `would_publish.disabled_providers` | 草稿里被停用的 provider 数量（如实汇总） |
| `would_publish.deployments_behind_disabled_providers` | 部署本身 active、但其 provider 已停用的部署数 |
| `issues[].severity` | `blocker` = **可行动的配置 / 可用流量发现**（发布这份目录后某个模型或路由**跑不起来**）；`hint` = **网络探测提示**（advisory、**不代表**模型故障）。**整份 issues 清单都是 advisory** |
| `issues[].code` | `provider_disabled` / `deployment_no_account` / `route_capabilities_narrowed` / `model_not_dispatchable`（blocker）；`account_inventory_unavailable` / `probe_failed` / `probe_unsupported` / `probe_unconfirmed`（hint） |
| `summary.all_probes_ok` | 只有**每个**探测都 `verified` 才为 true |
| `summary.account_inventory_checked` | 「无账号」判定是否**对每个 provider 都真的做了**。false = 清单读面不可用**或某次读失败** ⇒ 判定被**跳过**（未知，不是无账号） |

**HTTP 200 不等于每个 `probe.ok` 都是 true**：200 只说明「预演报告生成成功」。
逐条结论看 `probes[]` 的 `probe_outcome`，汇总看 `summary`。

**HTTP 200 + 一条 `blocker` 也不等于正式发布会被拒**：`blocker` 是**可行动的
发现**，不是发布闸。正式发布**不读这份预演报告**。真正会拒绝发布的是
**共享发布闸的硬校验** —— 草稿里不支持的策略/路由配置（不在支持集的
`pool_strategy`、词表外的路由 `capabilities`）：预演与正式发布给出**同一个
错误**（HTTP 400，点名对象 ID 与替代配置），出现在**错误**里而**不是** 200
报告里。本期**不为** `blocker` 类发现加硬闸 —— 停用 provider / 无账号 /
能力收窄由目录发布态与调度判定负责，预演只负责把它们**如实说出来**。

#### POST /admin/deployments/:id/probe

对一条部署的上游发一次**只读**探测：`GET {base_url}/models`。**默认不触发
付费推理**——探测读的是供应商的模型列表端点，不是推理端点。

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "deployment_id": "…", "ok": false, "status": 404, "latency_ms": 12,
    "error_summary": "upstream returned HTTP 404 Not Found — the vendor does not expose a model-list endpoint at this base_url; this probe method cannot confirm connectivity (not evidence of an unhealthy model; a base_url missing a path segment yields the same 404)",
    "credential_state": "decrypted", "probe_method": "connectivity",
    "probe_outcome": "unsupported", "probe_supported": false,
    "inference_verified": false,
    "description": "the vendor does not expose a model-list endpoint here — this probe method cannot confirm connectivity; this is NOT a model fault"
  }
}
```

**三件事必须分开看**：

| 维度 | 字段 | 取值 |
|---|---|---|
| 凭据**材料**测试 | `credential_state` | `decrypted`（材料解开且可用）/ `missing`（该 provider 没有可用凭据）/ `unusable`（有凭据但材料解不开） |
| **指定**连通性探测 | `probe_method` + `probe_outcome` | `connectivity`+`verified`（连通性已确认）/ `failed`（端点存在但没成功）/ `unsupported`（**供应商不提供该端点**，此探测方式无法确认）/ `unconfirmed`（没得到任何答复） |
| 本次**没有**做真实推理 | `inference_verified` | 恒为 `false` —— `ok:true` 只表示「这条部署的上游连通」，**绝不**表示「模型答过」 |

**鉴权/版本头按协议设置**（与派发路径同一个适配器）：`openai_chat` /
`openai_responses` 走 `Authorization: Bearer`；`anthropic_messages` 走
`x-api-key` + `anthropic-version`。`anthropic_messages` + OAuth 凭据是
**明确不支持**的组合：出站前拒绝，绝不把 OAuth 令牌塞进 API-key 槽。
探测还复用部署的 `config.headers`（例如供应商版本、租户或路由头），
与派发保持一致。非法结构和覆盖认证/追踪边界的保留头在出站前拒绝，
不把缺少必需自定义头造成的拒绝误当成部署连通性结论。

失败一律 in-band（HTTP 200 + `ok:false`）；只有「部署不存在」这类硬错误才
走 envelope（404）。`error_summary` 永不包含凭据材料。

---

### Dashboard 运营接口（/admin/ops/*、/admin/users/*）

替代 dashboard 原有的 SSH+psql 直查/直写生产库路径。全部挂在 `adminGroup`（`RateLimit(30,60)` + `InternalAppAuth`），请求头 `X-App-ID` + `X-App-Secret`，鉴权失败一律 401。响应包络 `{code, data, message}`，`code` 等于 HTTP 状态码数字（成功为 0）；`message` 为面向运营的中文文案，调用方直接透传展示即可，不要解析 `code` 做分支。输出时间一律 ISO 8601 UTC 秒级（`2026-09-23T08:00:00Z`）。

#### GET /admin/ops/metrics

运营指标（用户数 / 付费用户 / 营收），替代 dashboard `ops.js` 的 4 条 SQL。

| 参数 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `tz` | 否 | `Asia/Shanghai` | IANA 时区名，`time.LoadLocation` 可加载，否则 400 |

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "users":     { "total": 1000, "today": 3, "week": 20, "month": 80 },
    "paidUsers": {
      "cumulative": { "total": 120, "today": 1, "week": 5, "month": 15 },
      "active":     { "total": 100, "today": 1, "week": 4, "month": 12 }
    },
    "revenue":   { "total": 12345.6, "today": 19.9, "week": 99.5, "month": 298.5 }
  }
}
```

口径（与 dashboard 既有 SQL 严格一致）：

- 边界：`today/week/month` 起点 = `tz` 时区内当日 00:00 / 本周一 00:00 / 本月 1 日 00:00（周一起点与 PG `date_trunc('week')` 一致），新增按对应时间戳归属。
- `users`：`status != 'deleted'` 的用户数；新增按 `users.created_at`。
- `paidUsers.cumulative`：历史上有过支付成功的去重用户数。支付事实源统一为「每订单最近一次成功支付」（`SELECT order_id, max(paid_at) FROM payments WHERE status='paid' GROUP BY order_id`）再 JOIN orders——一单多次支付尝试不会重复计数；新增按 `paid_at`。
- `paidUsers.active`：当前持有 `status='active'` 且未过期、套餐 `price > 0` 订阅的去重用户数（排除 free/trial）；新增按 `subscriptions.created_at`。
- `revenue`：同一支付事实源 JOIN orders 的 `amount` 合计（元）。
- 无 `downloads` 字段（下载量仍走 nginx 日志路径）。

#### GET /admin/users/search

用户搜索。匹配语义：`users.id` 精确匹配，或昵称 / identity 邮箱 / identity provider_uid 的 ILIKE 模糊匹配（`%`、`_`、`\` 已按字面转义）。

| 参数 | 必填 | 说明 |
|---|---|---|
| `q` | 是 | trim 后为空 → 400；服务端截断至 64 字符 |

**响应（200）**：按注册时间倒序，最多 20 个用户；无 identity 的用户 `identities` 为空数组。

```json
{
  "code": 0,
  "data": {
    "users": [
      {
        "id": "3f6b0d4e-7c2a-4c1a-9a4b-2f2c0d5e8a11",
        "nickname": "爱丽丝",
        "status": "active",
        "createdAt": "2026-09-01T08:00:00Z",
        "identities": [
          { "provider": "wechat", "providerUid": "oXyz...", "email": "a@example.com" }
        ]
      }
    ]
  }
}
```

#### GET /admin/users/:id

用户详情。`:id` 必须是 canonical UUID（大小写不敏感），否则 400；用户不存在 → 404。

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "user": { "id": "...", "nickname": "爱丽丝", "status": "active", "createdAt": "..." },
    "identities": [ { "provider": "wechat", "providerUid": "...", "email": null } ],
    "activeSubscription": {
      "planId": "monthly",
      "startedAt": "...",
      "expiresAt": "2026-10-23T08:00:00Z",
      "planIsActive": true,
      "price": 19.9
    },
    "history": [
      { "planId": "monthly", "status": "active", "startedAt": "...", "expiresAt": "...", "createdAt": "..." }
    ]
  }
}
```

- `activeSubscription` 与 `history` **只覆盖 kaya-membership 会员订阅**（027 后同一用户可同时持有 coding-plan 订阅，不会串入）；无 active 会员订阅时 `activeSubscription` 为 `null`。
- `expiresAt: null` 表示终身 VIP；`planIsActive: null` 表示套餐行已不存在。
- `history` 为该用户会员订阅按创建时间倒序最近 5 条。

#### POST /admin/users/:id/vip

给用户的 kaya-membership 会员加时长（唯一写接口）。

**请求**：

- 路径 `:id`：UUID 校验同上。
- Body（JSON，严格解码，拒绝未知字段）：`{ "days": 30 }`，`days` 为 1–3650 的整数，否则 400。
- 请求头 `Idempotency-Key`（可选，≤128 字符）：提供时幂等——同一 `(app, key)` 重放返回首次成功的响应，不重复加时长、不写第二条审计。**dashboard 端必须总是携带**（例如每次表单提交生成一个 UUID）。

**响应（200）**：

```json
{
  "code": 0,
  "data": {
    "action": "extended",
    "planId": "monthly",
    "before": { "planId": "monthly", "expiresAt": "2026-10-01T12:00:00Z" },
    "after":  { "planId": "monthly", "expiresAt": "2026-10-31T12:00:00Z" }
  }
}
```

- `granted`：用户无 active 会员订阅，新插入 `monthly` 订阅，`before` 为 `null`。
- `extended`：已有 active 订阅，`expires_at = max(原到期时间, now) + days`（已过期未续期的 active 行从 now 起算）。`trial` 行允许延长（延长的是试用期），前端可按 `planId == "trial"` 提示。

业务规则（服务端唯一事实源，dashboard 不做判断）：

| HTTP | 场景 | message 示例 |
|---|---|---|
| 400 | UUID 非法 / days 越界或非整数 / body 含未知字段 / Idempotency-Key 超长 | `非法用户 ID: …`、`非法天数（应为 1-3650 的整数）` |
| 401 | App 鉴权失败 | （中间件统一响应） |
| 404 | 用户不存在 | `用户不存在` |
| 409 | 终身 VIP（`expires_at` 为空） | `该用户是终身 VIP（expires_at 为空），不支持加时长` |
| 409 | 订阅在已退役套餐上（`is_active` 非 true、套餐行缺失，或 `free`/`quarterly`） | `该订阅在已退役套餐（quarterly）上，需人工处理` |
| 409 | 预读后订阅被并发取消 | `订阅状态已变化（可能刚被取消），请刷新后重试` |
| 500 | 内部错误（如 `monthly` 套餐缺失） | `internal error` |

只动 `status='active'` 且 `product_code='kaya-membership'` 的订阅行或插入新行，绝不触碰 `cancelled`/`expired` 行。成功与拒绝（409）都会写 `audit_log` 行（`actor = admin:<app_id>`，`action = vip.grant / vip.extend / vip.reject`，`target = user:<id>`，context 含 days / before_expires_at / after_expires_at / reject_reason / idempotency_key），与订阅变更同一事务提交。

---

### GitHub OAuth 授权码流程

> **设计原则**：所有 OAuth provider 凭据（client_secret、access_token）由 yunhou 持有并使用，BFF 不接触任何长期秘密。BFF 端只持有 `client_id`（明文）+ 一次性 redirect_uri 白名单条目。

适用场景：消费 app 需要让终端用户用 GitHub 账号登录。Yunhou 仅支持 GitHub OAuth 重定向流程——**`POST /auth/login` 已下线**（任何请求会得到 404），所有 GitHub 登录必须走下方流程。

#### 配置（运营侧）

1. 在 GitHub 后台（https://github.com/settings/developers）注册一个 OAuth App。
2. 把 `client_id` 和 `client_secret` 写入 `apps.config.oauth_providers.github`：

   ```json
   {
     "oauth_providers": {
       "github": {
         "client_id": "Iv1.xxxxxxxxxxxxxxx",
         "client_secret": "<plaintext — server-side only>",
         "callback_urls": [
           "https://yundian.com/auth/callback",
           "https://yundian.com/mobile/auth/callback"
         ]
       }
     }
   }
   ```

   - `client_secret` 仅 yunhou-users 使用，永不下发到 BFF
   - `callback_urls` 必须全部是 `https://`，或 `http://localhost` / `http://127.0.0.1` / `http://[::1]`（本地开发用）
   - 一份 OAuth App 多个 callback URL 是合法的（如 web / iOS / Android 共用）

3. 设置环境变量 `OAUTH_STATE_SECRET`（必需，至少 32 个字符的随机串，建议 `openssl rand -hex 32` 生成）—— 用于 state token 的 HMAC 签名。state token 由 `/auth/{github,wechat}/*` 两个 provider 共用（provider-agnostic），多实例部署必须共享同一个值。启动时 `Validate()` 会拒绝过短的值。

#### 流程

```
终端用户           BFF               yunhou-users            GitHub
   │                │                    │                    │
   │ 点登录按钮      │                    │                    │
   │ ────────────→ │                    │                    │
   │                │ GET /auth/github/redirect?app_id=yundian  │
   │                │   &redirect_uri=... │                    │
   │                │ ───────────────→   │                    │
   │                │                    │ 验证 app_id +      │
   │                │                    │ redirect_uri 白名单│
   │                │                    │ 签 HMAC state      │
   │                │ ← 302 ─────────────│                    │
   │                │     Location:     │                    │
   │                │     https://github.com/login/oauth/authorize?│
   │                │       client_id=Iv1.x&redirect_uri=...&    │
   │                │       state=HMAC(...)|                   │
   │ ← 浏览器跳 ──→│                    │                    │
   │                │                    │                    │
   │ 用户在 GitHub 授权                       │                    │
   │                │                    │                    │
   │                │ ← GitHub 回调 ─────────────────────→│
   │                │   /auth/github/callback              │
   │                │   ?code=...&state=...&app_id=yundian │
   │                │                    │                    │
   │                │                    │ 验证 state HMAC   │
   │                │                    │ client_secret 换   │
   │                │                    │ GitHub access_token│
   │                │                    │ 调 /user + /user/   │
   │                │                    │   emails            │
   │                │                    │ 丢弃 access_token │
   │                │                    │ 签发 yunhou JWT    │
   │ ← 302 跳 BFF ──│                    │                    │
   │   #token=...   │                    │                    │
   │ ←──────────────│                    │                    │
   │                │                    │                    │
   │ BFF 从 URL     │                    │                    │
   │ fragment 读    │                    │                    │
   │ yunhou JWT     │                    │                    │
```

#### GET /auth/github/redirect

发起登录的入口。**不需要鉴权**。

**查询参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `app_id` | 是 | Yunhou app 标识 |
| `redirect_uri` | 是 | GitHub 授权完成后的回调 URL，必须命中 `apps.config.oauth_providers.github.callback_urls` 中的某一项 |

**响应（302）**：跳转 `https://github.com/login/oauth/authorize?...&state=<HMAC>`。

**错误响应**：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `missing app_id` / `missing redirect_uri` | `app_id` 或 `redirect_uri` 缺失 |
| 400 | `redirect_uri not in callback_urls whitelist` | `redirect_uri` 不在 callback_urls 白名单 |
| 403 | `app is disabled` | app 已停用 |
| 404 | `app not found` | `app_id` 不存在 |
| 404 | `github login not configured` | app 未配置 GitHub OAuth |
| 500 | `failed to read app config` / `failed to build authorize url` | 内部错误 |

#### GET /auth/github/callback

GitHub 回调入口。**不需要鉴权**，但 `state` 必须有效。

**查询参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `code` | 是 | GitHub 授权码 |
| `state` | 是 | `/redirect` 签发的 HMAC state |
| `app_id` | 是 | 与 `/redirect` 时一致 |

yunhou 完成 code 换 token、拉用户信息、签发 yunhou JWT，然后 302 跳回 BFF 的 callback URL，yunhou JWT 放在 URL fragment 里：

```
https://yundian.com/auth/callback#token=<yunhou_access>&refresh_token=<yunhou_refresh>&user_id=<uuid>&has_access=<bool>
```

BFF 在前端读 `window.location.hash` 解析参数。**fragment 不会被浏览器发送到服务器或 referer 头**，所以 access_token 不会泄漏。

**错误响应**：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `missing app_id` / `missing code or state` | `code` / `state` / `app_id` 缺失 |
| 400 | `invalid state` | state 无效或过期（5 分钟） |
| 400 | `invalid callback index` | callback 索引越界 |
| 400 | `github login not configured` | 罕有：config JSON 解析失败的 fallback（message 与下方 404 相同，但触发条件不同——通常是 `apps.config.oauth_providers.github` 结构异常，需要运营侧修复） |
| 404 | `app not found` | `app_id` 不存在 |
| 404 | `github login not configured` | app 未配置 GitHub OAuth |
| 500 | `login failed` | 内部错误（auth service 未预期异常） |
| 502 | `github upstream error` | GitHub 上游调用失败（网络、过期、配额） |

> GitHub `?error=access_denied` 等授权失败参数走另一条路径：state + app 校验通过后会**直接 302 跳回 BFF**，在 URL fragment 里塞 `error=...&error_description=...`（不返回 JSON）。BFF 端需在 `redirect_uri` 落地的回调页同时处理 fragment 里的 `token` 和 `error`。

#### 边界总结

| 信息 | yunhou 持有？ | BFF 能拿到？ |
|---|---|---|
| GitHub `client_id` | ✓ | ✓（明文） |
| GitHub `client_secret` | ✓ | ✗ |
| `callback_urls` 白名单 | ✓ | ✗ |
| GitHub `access_token`（回调后） | ✓（用即丢） | ✗ |
| yunhou `access_token` | yunhou 签发 | ✓（fragment 里） |

---

### WeChat OAuth 扫码登录流程

> **设计原则**：与 GitHub 流程同构——所有 OAuth provider 凭据（app_secret、access_token、refresh_token）由 yunhou 持有并使用，BFF 不接触任何长期秘密。BFF 端只持有 `app_id`（明文）+ 一次性 redirect_uri 白名单条目。

适用场景：消费 app 需要让终端用户用微信扫码登录（PC 浏览器场景）。Yunhou 通过 `open.weixin.qq.com/connect/qrconnect` 渲染二维码，用户用手机微信扫码并在手机上确认授权后，微信回调 yunhou 完成登录。所有 WeChat 登录必须走下方流程。

> **与 GitHub 的差异**：
> - 用户授权方式不同——GitHub 是浏览器内点同意，WeChat 是 PC 浏览器展示二维码 + 手机微信扫码
> - WeChat 多了一次 `/sns/userinfo` 调用，且**必须**返回 `unionid`，否则拒绝登录（`reason=wechat_no_unionid`）
> - state token 完全共用 GitHub 那套——`(app_id, callback_index)` 绑定，HMAC 签名，5 分钟过期

#### 配置（运营侧）

1. 在[微信开放平台](https://open.weixin.qq.com)注册一个**网站应用**（注意：不是公众号 / 小程序 / 移动应用；只有「网站应用」走 `qrconnect` 扫码登录流程）。审核通过后获得 `AppID` 和 `AppSecret`。
2. 把 `app_id` 和 `app_secret` 写入 `apps.config.oauth_providers.wechat`：

   ```json
   {
     "oauth_providers": {
       "wechat": {
         "app_id": "wx0123456789abcdef",
         "app_secret": "<32 chars plaintext — server-side only>",
         "callback_urls": [
           "https://yundian.com/auth/wechat-callback",
           "https://yundian.com/mobile/auth/wechat-callback"
         ]
       }
     }
   }
   ```

   - `app_id` 必须匹配正则 `^wx[0-9a-fA-F]{16}$`——`wx` 前缀严格小写，16 位十六进制区分大小写（Tencent 偶发分配大写 A-F）
   - `app_secret` 必须是恰好 32 字符
   - `app_secret` 仅 yunhou-users 使用，永不下发到 BFF
   - `callback_urls` 必须全部是 `https://`，或 `http://localhost` / `http://127.0.0.1` / `http://[::1]`（本地开发用）
   - 一份网站应用多个 callback URL 是合法的（如 web / iOS / Android 共用）

3. **跨 app unionid 统一**：所有 Yunhou 消费 app 的「网站应用」必须注册在**同一个微信开放平台账号**下。这是 Tencent 侧要求，不在代码层校验。运营侧在 app 上线手册里说明。

4. 设置环境变量 `OAUTH_STATE_SECRET`（必需，至少 32 个字符的随机串，建议 `openssl rand -hex 32` 生成）—— 与 GitHub 流程共用同一个变量。启动时 `Validate()` 会拒绝过短的值。

#### 流程

```
终端用户        BFF           yunhou-users                  微信
   │             │                 │                        │
   │ 点登录      │                 │                        │
   │ ──────────→│                 │                        │
   │             │ GET /auth/wechat/redirect?app_id=yundian │
   │             │   &redirect_uri=... │                   │
   │             │ ─────────────→   │                        │
   │             │                 │ 验证 app_id +           │
   │             │                 │ redirect_uri 白名单     │
   │             │                 │ 签 HMAC state           │
   │             │ ← 302 ──────────│                        │
   │             │   Location:     │                        │
   │             │   https://open.weixin.qq.com/connect/qrconnect?│
   │             │     appid=wx...&redirect_uri=...&         │
   │             │     state=HMAC(...)#wechat_redirect       │
   │             │                 │                        │
   │ 浏览器展示     │                 │                        │
   │ 二维码        │                 │                        │
   │             │                 │                        │
   │ 用手机微信                       │                        │
   │ 扫码 + 确认 ─────────────────→│                        │
   │             │                 │                        │
   │             │ ← 微信回调 ──────────────────────────────│
   │             │   /auth/wechat/callback                   │
   │             │   ?code=...&state=...&app_id=yundian    │
   │             │                 │                        │
   │             │                 │ 验证 state HMAC        │
   │             │                 │ 拿 app_secret 换        │
   │             │                 │   WeChat access_token  │
   │             │                 │   (GET /sns/oauth2/access_token)
   │             │                 │ 拿 access_token+openid │
   │             │                 │   拉用户信息            │
   │             │                 │   (GET /sns/userinfo)   │
   │             │                 │ 校验 unionid 必非空 ──→│
   │             │                 │ 丢弃 access_token       │
   │             │                 │ 丢弃 WeChat refresh_token │
   │             │                 │ 签发 yunhou JWT         │
   │ ← 302 跳 BFF ─│                 │                        │
   │   #token=... │                 │                        │
   │ ←──────────│                 │                        │
   │             │                 │                        │
   │ BFF 从 URL  │                 │                        │
   │ fragment 读 │                 │                        │
   │ yunhou JWT  │                 │                        │
```

> **WeChat `?error=access_denied` 等授权失败参数走另一条路径**：state + app 校验通过后会**直接 302 跳回 BFF**，在 URL fragment 里塞 `error=...&error_description=...`（不返回 JSON）。BFF 端需在 `redirect_uri` 落地的回调页同时处理 fragment 里的 `token` 和 `error`。
>
> **缺失 unionid 的拒绝路径**：`/sns/userinfo` 未返回 `unionid`（通常说明该网站应用没有绑定到用于跨 App 身份统一的同一微信开放平台账号；网站应用流程只请求 `snsapi_login`）→ yunhou 不会签发 yunhou JWT，而是直接 302 跳回 BFF，`#error=auth_failed&reason=wechat_no_unionid`。BFF 必须在回调页识别这个 reason 并展示对应文案。

#### GET /auth/wechat/redirect

发起扫码登录的入口。**不需要鉴权**。

**查询参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `app_id` | 是 | Yunhou app 标识 |
| `redirect_uri` | 是 | 微信回调完成后跳转的 BFF URL，必须命中 `apps.config.oauth_providers.wechat.callback_urls` 中的某一项 |

**响应（302）**：跳转 `https://open.weixin.qq.com/connect/qrconnect?appid=...&redirect_uri=...&response_type=code&scope=snsapi_login&state=<HMAC>#wechat_redirect`。`#wechat_redirect` 片段是腾讯侧要求的，缺失会导致「该链接无法访问」。

**错误响应**：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `app_id and redirect_uri are required` | `app_id` 或 `redirect_uri` 缺失 |
| 400 | `redirect_uri not in callback_urls whitelist` | `redirect_uri` 不在 callback_urls 白名单 |
| 403 | `app is inactive` | app 已停用 |
| 404 | `app not found` | `app_id` 不存在 |
| 404 | `wechat oauth not configured for app` | app 未配置 WeChat OAuth 块 |
| 500 | `invalid app config` | config JSON 解析失败或块结构异常 |
| 500 | `build authorize url` | state 签发等内部异常 |

#### GET /auth/wechat/callback

微信扫码授权完成后的回调入口。**不需要鉴权**，但 `state` 必须有效。

**查询参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `code` | 是 | 微信授权码 |
| `state` | 是 | `/redirect` 签发的 HMAC state |
| `app_id` | 是 | 与 `/redirect` 时一致 |

yunhou 完成 code 换 token、调用 `/sns/userinfo` 拿 unionid、签发 yunhou JWT，然后 302 跳回 BFF 的 callback URL，yunhou JWT 放在 URL fragment 里：

```
https://yundian.com/auth/wechat-callback#token=<yunhou_access>&refresh_token=<yunhou_refresh>&user_id=<uuid>&has_access=<bool>
```

BFF 在前端读 `window.location.hash` 解析参数。**fragment 不会被浏览器发送到服务器或 referer 头**，所以 access_token 不会泄漏。

**错误响应（JSON 路径）**：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `app_id, code, state are required` | 必填参数缺失 |
| 400 | `invalid state` | state 无效或过期（5 分钟） |
| 400 | `invalid callback index` | state 里绑定的 callback 索引越界 |
| 400 | `<error>: <error_description>` | 微信侧授权失败（state 验证失败的 JSON fallback） |
| 404 | `app not found` | `app_id` 不存在 |
| 404 | `wechat oauth not configured for app` | app 未配置 WeChat OAuth |
| 500 | `invalid app config` | config JSON 解析失败 |
| 500 | `exchange code` | code 换 token 失败（非上游错误的兜底） |
| 500 | `fetch profile` | `/sns/userinfo` 失败（非上游错误的兜底） |
| 500 | `login` | auth service 内部异常 |

**错误响应（BFF fragment 路径，302 跳转）**：

> 以下错误**不返回 JSON**，而是 302 跳回 BFF 的 `redirect_uri` 并在 URL fragment 里塞 `error=auth_failed&reason=<reason>`：

| reason | 触发条件 |
|---|---|
| `wechat_upstream` | 微信上游调用失败（`/sns/oauth2/access_token` 或 `/sns/userinfo` 返回非 2xx / errcode ≠ 0 / 网络错误 / 解码失败 / 空 openid 等） |
| `wechat_no_unionid` | `/sns/userinfo` 响应中 `unionid` 字段为空；通常说明网站应用未绑定在要求的同一微信开放平台账号下 |
| `user_not_found` | 防御性：JWT 主题无法解析到用户行（理论上不应发生）；`ErrUserDeleted` 也归并到此 reason |
| `user_suspended` | 用户账号被停用 |
| ~~`subscription_expired`~~ | **已弃用（2026-07-23）**：身份层与能力层解耦后，`findUsableSubscription`/`ErrSubscriptionExpired` 不再在 OAuth callback 触发登录失败；过期订阅表现为登录/refresh 输出或 OAuth callback fragment 中 `has_access=false`，浏览器可落在 `/console` + 续费 banner。该 reason 保留在 BFF 上但不再由 Yunhou 发出 — 若再次出现，说明别处出现了回归。 |
| `app_not_found` / `app_disabled` | `app_id` 不存在或已停用 |

#### 边界总结

| 信息 | yunhou 持有？ | BFF 能拿到？ |
|---|---|---|
| WeChat `app_id` | ✓ | ✓（明文，会出现在 `qrconnect` URL 里） |
| WeChat `app_secret` | ✓ | ✗ |
| `callback_urls` 白名单 | ✓ | ✗ |
| WeChat `access_token`（回调后） | ✓（用即丢——仅调一次 `/sns/userinfo`） | ✗ |
| WeChat `refresh_token`（回调后） | ✓（立即丢弃，无后续用途） | ✗ |
| `unionid`（用户身份锚） | ✓（DB 持久化：`social_identities.provider_uid = "wechat_" + unionid`） | ✗ |
| yunhou `access_token` | yunhou 签发 | ✓（fragment 里） |

> **跨 app unionid 统一**：yunhou 要求所有消费 app 的微信「网站应用」必须注册在**同一个微信开放平台账号**下。这样同一微信用户在不同 Yunhou 消费 app 上登录时，`unionid` 相同 → `provider_uid` 相同 → 落到同一个 Yunhou 用户行。如果违反这条（运营侧把不同 app 注册在不同的开放平台账号下），同一个微信用户会在 Yunhou 产生多个独立账号，跨 app 身份统一这条产品原则会失效。这是 Tencent 侧要求，代码层不强制。

---

### Google OAuth 登录流程（仅国际版）

> **设计原则**：与 GitHub / WeChat 流程同构——`client_secret`、换回的 Google `access_token` 由 yunhou 持有并使用，BFF 不接触任何长期秘密。Google 登录仅在国际版（`intl`）启用，国内版（`cn`）不配置 `oauth_providers.google` 即可（请求自动返回 404）。完整的 Website / BFF / Kaya 桌面端跨仓改造细节请参见 [google-oauth-integration-handoff.md](./api/google-oauth-integration-handoff.md)。

#### 配置（运营侧）

1. 在 Google Cloud Console（Google Auth Platform）配置 External OAuth Consent Screen（scope 仅需基础 `openid`、`email`、`profile`），创建 **Web application** 类型的 OAuth 2.0 Client ID，并将 BFF 回调地址登记到 **Authorized redirect URIs**。
2. 把 `client_id`、`client_secret` 和 `callback_urls` 写入 `apps.config.oauth_providers.google`（`PATCH /admin/apps/:id`）：

   ```json
   {
     "oauth_providers": {
       "google": {
         "client_id": "1234567890-xxx.apps.googleusercontent.com",
         "client_secret": "<GOCSPX-... server-side only>",
         "callback_urls": [
           "https://yunhou.ai/auth/callback/google",
           "https://yunhou.ai/auth/kaya-bridge/google"
         ]
       }
     }
   }
   ```

   - `client_secret` 仅 yunhou-users 使用，在 `GET /apps*` 响应中脱敏为 `"***"`，永不下发到 BFF
   - `callback_urls` 必须全部是 `https://`，或 `http://localhost` / `http://127.0.0.1` / `http://[::1]`（本地开发用）

3. 共用环境变量 `OAUTH_STATE_SECRET`（与 `/auth/{github,wechat}/*` 同源，至少 32 个字符）。

#### 流程

```
终端用户           BFF               yunhou-users            Google
   │                │                    │                    │
   │ 点 Google 登录 │                    │                    │
   │ ─────────────→ │                    │                    │
   │                │ GET /auth/google/redirect?app_id=...    │
   │                │   &redirect_uri=...│                    │
   │                │ ───────────────→   │                    │
   │                │                    │ 校验 app_id +      │
   │                │                    │ callback_urls 白名单│
   │                │                    │ 签发 HMAC state    │
   │                │ ← 302 ─────────────│                    │
   │                │   accounts.google.com/o/oauth2/v2/auth  │
   │ ← 浏览器跳 ──→ │                    │                    │
   │ 用户在 Google 授权                                       │
   │                │ ← 回调到 BFF，转发 /auth/google/callback │
   │                │   ?code=...&state=...&app_id=...        │
   │                │                    │ POST oauth2.googleapis.com/token
   │                │                    │ GET openidconnect.googleapis.com/v1/userinfo
   │                │                    │ 校验 sub + email_verified
   │                │                    │ 丢弃 Google token  │
   │                │                    │ 签发 yunhou JWT    │
   │ ← 302 跳 BFF ──│                    │                    │
   │   #token=...   │                    │                    │
```

#### GET /auth/google/redirect

发起 Google 登录的入口。**不需要鉴权**。

**查询参数**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `app_id` | 是 | Yunhou app 标识 |
| `redirect_uri` | 是 | 授权完成后的 BFF 回调 URL，必须命中 `apps.config.oauth_providers.google.callback_urls` 中的某一项 |

**响应（302）**：跳转 `https://accounts.google.com/o/oauth2/v2/auth?client_id=...&redirect_uri=...&response_type=code&scope=openid+email+profile&state=<HMAC>&prompt=select_account`。

**错误响应**：

| HTTP | message | 触发条件 |
|---|---|---|
| 400 | `missing app_id` / `missing redirect_uri` | 参数缺失 |
| 400 | `redirect_uri not in callback_urls whitelist` | `redirect_uri` 不在白名单 |
| 404 | `app not found` | `app_id` 不存在或已停用 |
| 404 | `google login not configured` | app 未配置 Google OAuth |
| 500 | `failed to read app config` / `failed to build authorize url` | 内部错误 |

#### GET /auth/google/callback

Google 授权回调入口。**不需要鉴权**，但 `state` 必须有效。

**查询参数**：`code`、`state`、`app_id`（均必填）。

成功后 302 跳回 BFF 的 `redirect_uri`，将 yunhou JWT 放在 URL fragment 中：
```text
https://yunhou.ai/auth/callback/google#token=<yunhou_access>&refresh_token=<yunhou_refresh>&user_id=<uuid>&has_access=<bool>
```

**错误响应（BFF fragment 路径，302 跳转）**：

- Google 返回 `?error=...`（且 `state` 验证通过）：302 跳回 BFF `#error=<err>&error_description=<desc>`。
- 上游换 token 或拉 userinfo 失败：302 跳回 BFF `#error=auth_failed&reason=google_upstream`。
- `AuthService` 预期拒登错误：302 跳回 BFF `#error=auth_failed&reason=<app_not_found|app_disabled|user_not_found|user_suspended>`。

**安全与埋点契约**：
- 身份主键：`provider = "google"`，`provider_uid = "google_" + sub`。
- 邮箱合并防护：仅当 Google `/v1/userinfo` 返回 `email_verified == true` 时才写入 `Email` 并参与同邮箱自动合并；未验证邮箱不会绑定或合并已有账号。
- PostHog `intl` 埋点：通过 Google 首次注册的新用户会触发 `signup_completed`（`region: "intl"`, `auth_provider: "google"`）与 `trial_started`（`region: "intl"`）。

#### 边界总结

| 信息 | yunhou 持有？ | BFF 能拿到？ |
|---|---|---|
| Google `client_id` | ✓ | ✓（明文） |
| Google `client_secret` | ✓ | ✗ |
| `callback_urls` 白名单 | ✓ | ✗ |
| Google `access_token` / `refresh_token` / `id_token` | ✓（仅用 `access_token` 调一次 `/v1/userinfo` 后全部丢弃） | ✗ |
| yunhou `access_token` | yunhou 签发 | ✓（fragment 里） |

---

### 支付接口

支付接口需要 JWT Bearer Token。所有订单、支付、退款只能由本人访问；所有权由服务端强制校验。

#### POST /payments/orders

创建订单（用户选择 plan 后发起支付）。

**请求体**：
```json
{"plan_id": "monthly", "channel": "wechat_pay"}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `plan_id` | 是 | 要购买的 Plan ID；Plan 必须启用且接受新订阅 |
| `channel` | 是 | `stripe` / `wechat_pay` / `alipay` / `paypal` / `paddle`；PayPal 与 Paddle 要求 `plan.currency=USD`，WeChat Pay 要求 `plan.currency=CNY` |

**响应（201）**：
```json
{
  "code": 0,
  "data": {
    "id": "order-uuid",
    "user_id": "user-uuid",
    "plan_id": "monthly",
    "amount": 29.9,
    "currency": "CNY",
    "status": "pending",
    "expires_at": "2026-06-23T08:30:00Z",
    "created_at": "2026-06-23T08:00:00Z",
    "updated_at": "2026-06-23T08:00:00Z"
  }
}
```

订单金额和币种分别快照自 `plan.price` 与 `plan.currency`，caller 不能覆盖。PayPal 订单仅接受 USD Plan，WeChat Pay 订单仅接受 CNY Plan；不匹配返回 400 `ErrPlanCurrencyMismatch`。Stripe / Alipay 没有额外的单币种限制，沿用 Plan 币种。

订单默认 30 分钟后过期，过期后由 sweeper 翻转为 `expired`。如果此后 webhook 到达，仍会"honor the payment"激活订阅（参见 webhook 文档 §8）。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid request body` | 请求体缺失或字段类型错误 |
| 400 | `plan not found` | `plan_id` 不存在 |
| 400 | `plan is inactive` | Plan 已停用 |
| 400 | `plan currency does not match order currency` (`ErrPlanCurrencyMismatch`) | Plan 币种不满足渠道要求（PayPal→USD，WeChat Pay→CNY） |
| 409 | `plan is not accepting new subscriptions` (`ErrPlanNotAcceptingNew`) | Plan 已停售新订阅（例如 legacy `quarterly`） |
| 409 | `user already has an active subscription` | 用户已有活跃订阅 |

#### GET /payments/orders

列出当前用户的订单（按 `created_at DESC`，最新在前）。只能看到自己的订单。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "order-uuid-2",
      "user_id": "user-uuid",
      "plan_id": "monthly",
      "amount": 29.9,
      "currency": "CNY",
      "status": "paid",
      "expires_at": "2026-07-23T08:30:00Z",
      "created_at": "2026-06-23T08:00:00Z",
      "updated_at": "2026-06-23T08:05:00Z"
    }
  ]
}
```

`data` 为订单数组（可能为空 `[]`），元素结构与 `GET /payments/orders/:id` 一致。

#### GET /payments/orders/:id

查询订单详情。只能查自己的订单；不是本人或 ID 不存在都返回 404（避免枚举）。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "order-uuid",
    "user_id": "user-uuid",
    "plan_id": "monthly",
    "amount": 29.9,
    "currency": "CNY",
    "status": "pending",
    "expires_at": "2026-06-23T08:30:00Z",
    "created_at": "2026-06-23T08:00:00Z",
    "updated_at": "2026-06-23T08:00:00Z"
  }
}
```

`status` 取值：`pending` / `paid` / `failed` / `refunded` / `cancelled` / `expired`。

**响应（404）**：
```json
{"code": 404, "message": "not found"}
```

#### DELETE /payments/orders/:id

取消未支付订单。只有 `pending` 状态可以取消；其他状态返回 409。

**响应（200）**：
```json
{"code": 0, "message": "cancelled"}
```

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 404 | `not found` | 订单不存在或不属于当前用户 |
| 409 | `order is not in pending status` | 订单已支付/已取消/已过期/已失败/已退款 |

#### POST /payments/orders/:order_id/confirm

前端 SDK 在收到 channel 回调后调用此接口做"快通道确认"。后端会与随后到达的 webhook 互为幂等。

**安全契约（2026-08 起）**：confirm 不再仅凭调用方声明就标记已支付——服务端必须先向渠道独立核实交易：

- `wechat_pay`：服务端以订单的 `out_trade_no` 发起 `QueryOrder`，要求 `trade_state=SUCCESS` 且 `transaction_id`、金额（≥ 订单快照金额）、币种全部匹配，否则 400。
- `stripe` / `paypal` / `alipay`：当前未接服务端查询客户端，confirm 一律返回 400 `payment confirmation is unavailable for this channel`——订单改由**签名验证过的渠道 webhook** 结算。

**请求体**：
```json
{
  "channel": "wechat_pay",
  "external_txn_id": "420000xxxx",
  "expires_at": "2026-07-23T00:00:00Z"
}
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `channel` | 是 | `stripe` / `wechat_pay` / `alipay` / `paypal` / `paddle` |
| `external_txn_id` | 是 | 渠道侧交易 ID（wechat_pay 会与上游查询结果比对） |
| `expires_at` | 否 | **已废弃：服务端不信任并忽略该 hint**。订阅过期时间由服务端按 `plan.interval_days` 推导（webhook 携带的渠道权威值会被 clamp 到同一上界） |

`amount` / `currency` **不接受 caller 输入**；订单行是权威来源。caller 输入金额会让用户把 $1 订单声称 $100。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "payment_id": "payment-uuid",
    "order_id": "order-uuid",
    "status": "paid",
    "activated_subscription": true,
    "was_late_payment": false
  }
}
```

`was_late_payment` 为 `true` 表示该订单已过期才确认成功（系统会 honor 该支付并激活订阅，对应 `audit_log` 记录 `late_payment_post_expiry`）。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid channel` | `channel` 取值不在 `stripe` / `wechat_pay` / `alipay` / `paypal` / `paddle` 之内 |
| 400 | `invalid request body` | 请求体缺失或字段类型错误 |
| 400 | `payment confirmation is unavailable for this channel; the order will be settled by the channel webhook` | 该渠道无服务端查询能力（stripe/paypal/alipay），由 webhook 结算 |
| 400 | `payment not confirmed by the channel` | 上游查询未显示与订单匹配的已结算交易（未支付 / txn 不匹配 / 金额不足） |
| 404 | `not found` | 订单不存在或不属于当前用户 |
| 409 | `order is in a non-recoverable terminal state` | 订单已是 `failed` / `refunded` 终态 |
| 409 | `order already has a paid payment on a different channel` | 该订单已有其他渠道的 paid 记录 |

#### GET /payments

列出当前用户的所有支付记录（无分页，按 `created_at` **降序**）。

> 注意：`paid_at`、`failed_reason`、`disputed_at`、`external_txn_id` 等字段带 `omitempty`——仅在适用状态出现，**缺席不等于 `null`**。例如 `paid` 状态没有 `failed_reason` 字段；BFF 解析时应做"字段是否存在"判断，不要假设值为 `null`。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440020",
      "order_id": "550e8400-e29b-41d4-a716-446655440015",
      "channel": "stripe",
      "external_txn_id": "pi_xxx",
      "amount": 29.9,
      "currency": "CNY",
      "status": "paid",
      "paid_at": "2026-06-23T08:00:30Z",
      "failed_reason": null,
      "disputed": false,
      "disputed_at": null,
      "raw_payload": "{\"id\":\"evt_xxx\",...}",
      "created_at": "2026-06-23T08:00:30Z",
      "updated_at": "2026-06-23T08:00:30Z"
    }
  ]
}
```

> `id` 是系统内部 UUID；渠道侧的交易 ID 是 `external_txn_id`（例如 Stripe 的 `pi_xxx`）。

`status` 取值：`pending` / `paid` / `failed` / `refunded`。

#### GET /payments/:id

查询支付详情。只能查自己的支付（通过 order → user_id 关联校验）。字段缺席语义与 `GET /payments` 相同（`omitempty`：`paid_at`/`failed_reason`/`disputed_at` 等仅在适用状态出现）。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440020",
    "order_id": "550e8400-e29b-41d4-a716-446655440015",
    "channel": "stripe",
    "external_txn_id": "pi_xxx",
    "amount": 29.9,
    "currency": "CNY",
    "status": "paid",
    "paid_at": "2026-06-23T08:00:30Z",
    "disputed": false,
    "raw_payload": "{\"id\":\"evt_xxx\",...}",
    "created_at": "2026-06-23T08:00:30Z",
    "updated_at": "2026-06-23T08:00:30Z"
  }
}
```

**响应（404）**：
```json
{"code": 404, "message": "not found"}
```

#### GET /payments/:id/refunds

列出某支付的所有退款记录。

**响应（200）**：
```json
{
  "code": 0,
  "data": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440030",
      "payment_id": "550e8400-e29b-41d4-a716-446655440020",
      "channel": "stripe",
      "user_id": "550e8400-e29b-41d4-a716-446655440002",
      "amount": 29.9,
      "reason": "用户申请",
      "idempotency_key": "user-req-001",
      "external_refund_id": "re_xxx",
      "status": "paid",
      "created_at": "2026-06-23T09:00:00Z",
      "updated_at": "2026-06-23T09:01:00Z"
    }
  ]
}
```

#### POST /refunds

发起退款。需要 `Idempotency-Key` 头（8-128 字符，`[A-Za-z0-9_.:-]+`）做 caller-retry 保护。

**请求体**：
```json
{"payment_id": "payment-uuid", "amount": 10.0, "reason": "用户申请"}
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `payment_id` | 是 | 支付 ID |
| `amount` | 是 | 退款金额，> 0 且 ≤ 该支付已 paid 的剩余可退额度 |
| `reason` | 否 | 退款原因 |

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440030",
    "payment_id": "550e8400-e29b-41d4-a716-446655440020",
    "channel": "stripe",
    "user_id": "550e8400-e29b-41d4-a716-446655440002",
    "amount": 10.0,
    "reason": "用户申请",
    "idempotency_key": "user-req-001",
    "external_refund_id": "re_xxx",
    "status": "pending",
    "created_at": "2026-06-23T09:00:00Z",
    "updated_at": "2026-06-23T09:00:00Z"
  }
}
```

退款 `status` 流转：`pending → paid`（渠道 webhook 确认）。**v1 不会产生 `failed` 状态**：渠道侧拒绝会直接以 `502 channel refund API call failed` 返回，发生在 INSERT 之前，不会留下 `failed` 记录。

> **不要把 `POST /refunds` 当成同步接口**——handler 调用 channel 退款 API 成功后立刻返回 `status: pending`，**不**会同步翻 `payment.status` 也不会立刻取消订阅。完整退款的 `payment.status → refunded` 与"取消该订单 plan 的活跃订阅"（不影响其他 plan 的订阅）由**随后的 channel webhook** 异步完成；部分退款不影响订阅。集成方需要通过 `GET /payments/:id` 或订阅查询接口跟踪最终结果，不要在 `POST /refunds` 返回 200 后立刻假设订阅已停。

**错误响应**：

| HTTP | message | 触发条件 |
|------|---------|----------|
| 400 | `invalid request body` | 请求体缺失或字段类型错误 |
| 400 | `missing Idempotency-Key header` | 缺少 `Idempotency-Key` 请求头 |
| 400 | `Idempotency-Key must be 8-128 characters` | key 长度不在 8–128 |
| 400 | `Idempotency-Key must match [A-Za-z0-9_.:-]+` | key 含非法字符 |
| 400 | `refund amount must be > 0 and <= payment amount` | `amount` 非法 |
| 400 | `sum of refunds would exceed payment amount` | 已退 + 本次超出支付金额 |
| 404 | `not found` | payment 不存在或不属于当前用户 |
| 409 | `payment is not in paid status` | payment 非 `paid` 状态 |
| 502 | `channel refund API call failed` | 渠道侧 API 调用失败 |

#### GET /refunds/:id

查询退款详情。只能查自己的退款（payment → order → user_id 关联校验）。

**响应（200）**：
```json
{
  "code": 0,
  "data": {
    "id": "550e8400-e29b-41d4-a716-446655440030",
    "payment_id": "550e8400-e29b-41d4-a716-446655440020",
    "channel": "stripe",
    "user_id": "550e8400-e29b-41d4-a716-446655440002",
    "amount": 10.0,
    "reason": "用户申请",
    "idempotency_key": "user-req-001",
    "external_refund_id": "re_xxx",
    "status": "paid",
    "created_at": "2026-06-23T09:00:00Z",
    "updated_at": "2026-06-23T09:01:00Z"
  }
}
```

**响应（404）**：
```json
{"code": 404, "message": "not found"}
```

---

### 渠道 Webhook 回调

POST `/webhooks/payment/:channel`，由渠道方调用，**不需要 JWT**，走签名校验。响应永远在事务提交后返回。错误响应分类：

| HTTP | message | 触发条件 | 渠道是否会重试 |
|------|---------|----------|---------------|
| 400 | `invalid signature` | 签名 / 时间戳 / replay window 校验失败 | 否（重试也是同样结果） |
| 404 | `unknown channel` | 该 channel 对应的 webhook secret/key 未配置（如 `STRIPE_WEBHOOK_SECRET` 空时 Stripe 收 404；`WECHAT_PAY_API_V3_KEY` 空时 WeChat 收 404；`ALIPAY_PUBLIC_KEY_PATH` 空时 Alipay 收 404；`PAYPAL_WEBHOOK_ID_SANDBOX` / `PAYPAL_WEBHOOK_ID_LIVE` 空时 PayPal 收 404）。这是"channel 没启用"语义，运营侧需检查对应 env 是否漏配 | 否（重试同样 404） |
| 500 | `signature verification failed` / `handler error` | 临时错误（DB 抖动、PayPal 上游 verify 接口超时等） | 是（渠道按其重试策略） |

成功响应统一格式（标准 envelope，alipay 渠道例外——按渠道契约返回纯文本 `success`）：

```json
{
  "code": 0,
  "data": {
    "received": true,
    "duplicate": false,
    "domain_action": "payment_paid"
  }
}
```

`domain_action` 取值：`payment_paid` / `payment_failed` / `refund_paid` / `payment_disputed` / `payment_dispute_closed` / `none`。其中 `none` 表示"事件类型不在我们关心的范围内"（被记账但不触发业务动作）。

**重要**：
- **判别 dedupe 请用 `duplicate: true`**，不要用 `domain_action == "none"`——后者只是"事件被记录但未触发业务动作"，不代表已处理。
- **dedupe 命中时 `domain_action` 字段为空字符串**（**不是** `none` 也不是某个已知值）——handler 在 dedupe 命中路径上不会经过 switch 分支直接返回。所以重复事件的真实 payload 是 `{"received": true, "domain_action": "", "duplicate": true}`。做 retry 决策时只信 `duplicate` 字段。

订阅过期时间通过 channel metadata 传入（RFC3339）：Stripe `data.object.metadata.sub_expires_at`、WeChat 解密后的 `resource.sub_expires_at`、Alipay form 字段 `sub_expires_at`、PayPal `resource.billing_info.next_billing_time`（renewal `PAYMENT.SALE.COMPLETED` 事件携带；其他事件若无则忽略）。**BFF 应把服务端 `/apps/:id/quote` 返回的 `sub_expires_at` 写入 checkout metadata**；webhook handler 不会重新计算收到的 metadata，而是按渠道回传值处理。

### Quote 路径 vs Confirm 路径：sub_expires_at 来源冲突

订单可能通过两条路径被标记为已支付——生产环境更常见的场景是 **race**（同一笔订单的 webhook 与前端 `/confirm` 几乎同时到达），而不是"业务上选哪条都行"：

- **Quote 路径**：`/quote` 返回 `sub_expires_at`，BFF 把它嵌入 channel checkout metadata（PayPal `metadata.sub_expires_at`，Stripe/WeChat/Alipay 等价字段）；channel webhook 到达后 yunhou 直接写入 `subscriptions.expires_at`
- **Confirm 路径**：`POST /payments/orders/:order_id/confirm` 由 BFF 在前端检测到 channel 支付成功时主动调用。**2026-08 起 confirm 的 `expires_at` hint 被服务端忽略**（防客户端自签发超长订阅）；且仅 `wechat_pay` 支持 confirm（服务端 `QueryOrder` 核实），其余渠道一律由 webhook 结算

服务端对过期时间的处理（`resolveSubExpiry`）：webhook 携带的渠道权威 hint 会被 clamp 到 `now + plan.interval_days` 上界——即使是真实渠道回传值也无法签发超出 plan 周期的订阅；无 hint 时由 plan 推导。

**推荐契约**（避免 last-write-wins 模糊性）：

1. **有 channel webhook 携带 `sub_expires_at` 的渠道**（Stripe / WeChat / Alipay / PayPal）：webhook 是权威源。`/confirm` 调用时**不要传 `expires_at`**（传了也会被忽略）
2. **`/quote` 的输出仅作为 webhook metadata 的来源**，不作为最终值——BFF 在 webhook 到达前可以展示它给用户，但订阅激活一律以 webhook payload 为准

如果你们的 Stripe / WeChat / Alipay / PayPal 流程会**并发触发** webhook 与 `/confirm`（前端轮询订单状态 + channel 同时回调的常见 race），请务必遵守契约 (1)，否则会出现"前端显示 7 天试用，但实际订阅 30 天"之类的对账漂移。

---

## 内部服务鉴权

`/apps/*`（除 `/apps/:id/plans` 与 `/apps/:id/quote` 外）和所有 `/admin/*` 路径走 `InternalAppAuth` 中间件，要求 BFF 调用方带两个头：

| Header | 说明 |
|---|---|
| `X-App-ID` | 调用的目标 app 的 `app_id`（必须存在、`is_active = true`） |
| `X-App-Secret` | 该 app 的 64 位十六进制共享密钥。**仅 `POST /admin/apps` 创建响应或 `POST /admin/apps/:id/rotate-secret` 响应里的 `data.secret` 一次性返回**——服务端只存 bcrypt 哈希，无法再读出 |

错误响应：

缺失 `X-App-ID` 会返回独立错误，便于调用方修正请求。提供 `X-App-ID` 后，其余失败路径使用统一的 `invalid app_secret`，避免通过差异化响应枚举 app 状态或 secret 配置。

| HTTP | message | 触发条件 |
|------|---------|----------|
| 401 | `missing X-App-ID header` | 缺少 `X-App-ID` |
| 401 | `invalid app_secret` | 其余鉴权失败：app 不存在/停用、缺少或不匹配 `X-App-Secret`、`secret_hash` 未初始化 |

**Rotation 流程**：怀疑 `X-App-Secret` 泄漏（例如 BFF 容器镜像被 pull 过、CI 缓存里出现过）时，立即调：

```bash
curl -X POST https://<YOUR_YUNHOU_HOST>/admin/apps/yundian/rotate-secret \
  -H "X-App-ID: yundian" \
  -H "X-App-Secret: <当前 secret>"
```

响应里 `data.secret` 是新的 64 位 hex，旧 secret 立即失效（**无 grace period**）。把新值部署到 BFF 后，下一次调用即生效。

**部署侧建议**：除了 `X-App-Secret` 服务端校验，部署侧也建议对所有走 `InternalAppAuth` 的端点做 nginx IP 白名单 / VPC 限制：
- `GET /apps`、`GET /apps/:id`
- `GET /apps/:id/provider-token/:channel`
- `GET /admin/plans`、`GET /admin/plans/:id`、`PATCH/DELETE /admin/plans/:id`、`POST /admin/plans`
- `POST /admin/apps`、`PATCH /admin/apps/:id`、`POST /admin/apps/:id/rotate-secret`

把 BFF 出口段固定下来。两层防御互不替代——服务端 secret 防的是凭据泄漏，IP 白名单防的是 endpoint 暴露面。

---

## JWT 验证

应用可以在本地验证 Access Token，无需每次都调用 Yunhou Users 服务端。

### 获取公钥

```
GET /.well-known/jwks.json
```

响应：
```json
{
  "keys": [
    {
      "kty": "RSA",
      "kid": "yunhou-users-rsa",
      "alg": "RS256",
      "use": "sig",
      "n": "<base64url-encoded-modulus>",
      "e": "AQAB"
    }
  ]
}
```

### JWT Claims

| Claim | 说明 |
|-------|------|
| `sub` | 用户 ID（UUID） |
| `iss` | 固定值 `"yunhou-users"`（服务端会校验） |
| `aud` | 登录时请求的 App ID（数组；服务端会校验是否包含 `app_id`） |
| `app_id` | 登录时请求的 App ID（与 `aud[0]` 一致） |
| `scope` | 有效订阅 Plan 的 Apps 列表（`[]string`）；无订阅、订阅过期或 Plan 停用时为 `[]` |
| `exp` | 过期时间（Unix 秒） |
| `iat` | 签发时间（Unix 秒） |

### 验证步骤

1. 获取 JWKS（建议缓存，TTL 建议 1 小时）
2. 使用 `kid=yunhou-users-rsa` 匹配公钥
3. 使用 RS256 算法验证 JWT 签名
4. 检查 `iss` 是否为 `"yunhou-users"`
5. 检查 `exp` 确认 Token 未过期
6. 检查 `aud` 包含目标 App ID

---

## 数据模型

### Plan

| 字段 | 类型 | 说明 |
|------|------|------|
| `id` | string | Plan ID（如 `monthly`, `quarterly`） |
| `name` | string | 显示名称 |
| `price` | decimal | 价格；必须 `>= 0` |
| `interval_days` | int | 订阅周期（天），0 表示永久；必须 `>= 0` |
| `apps` | string[] | 该 Plan 可访问的 App 列表；管理端写入时每个 App 必须存在且启用 |
| `is_active` | bool | 是否启用；停用后不授予访问 scope |
| `is_listed` | bool | 是否在商业目录中展示；与是否接受新订阅相互独立 |
| `accepting_new_subscriptions` | bool | 是否允许创建新订阅/订单；不影响既有订阅续费 |
| `currency` | string | 结算币种；只能是 `CNY` / `USD` / `EUR` |
| `trial_days` | int | 试用天数；必须 `>= 0`，quote 的权威来源 |
| `description` | string? | 可空的营销文案 |
| `display_order` | int | 目录排序值；数值越小越靠前 |
| `updated_at` | datetime | 更新时间；只读，由数据库 trigger 管理 |
| `created_at` | datetime | 创建时间 |

### App

| 字段 | 类型 | 说明 |
|------|------|------|
| `app_id` | string | App ID（如 `yundian`） |
| `name` | string | App 名称 |
| `description` | string | 描述 |
| `config` | jsonb | 扩展配置（可选，默认 `{}`） |
| `is_active` | bool | 是否启用 |
| `created_at` | datetime | 创建时间 |
| `updated_at` | datetime | 更新时间 |

### Subscription

| 字段 | 类型 | 说明 |
|------|------|------|
| `id` | string | 订阅 ID |
| `user_id` | string | 用户 ID |
| `plan_id` | string | 订阅的 Plan ID |
| `status` | string | 状态：`active` / `expired` / `cancelled` |
| `started_at` | datetime | 开始时间 |
| `expires_at` | datetime? | 过期时间，null 表示永不过期 |
| `external_subscription_id` | string? | 渠道侧订阅 ID（当前仅 PayPal 的 `I-...`）；非 PayPal 渠道该字段**缺席**（`omitempty`，不是 `null`）。用于 webhook 续费事件反查订阅 |
| `created_at` | datetime | 创建时间 |
| `updated_at` | datetime | 更新时间 |

### User

| 字段 | 类型 | 说明 |
|------|------|------|
| `id` | string | 用户 ID（UUID） |
| `nickname` | string? | 昵称 |
| `email` | string? | 邮箱 |
| `avatar_url` | string? | 头像 URL |
| `status` | string | 状态：`active` / `suspended` / `deleted` |
| `created_at` | datetime | 创建时间 |
| `updated_at` | datetime | 更新时间 |

### SocialIdentity

| 字段 | 类型 | 说明 |
|------|------|------|
| `id` | string | 身份 ID |
| `user_id` | string | 所属用户 |
| `provider` | string | 提供方：`github` / `wechat`（DB CHECK 约束还允许 `google`，但当前代码未启用） |
| `provider_uid` | string | 提供方用户 ID |
| `email` | string? | 关联邮箱 |
| `created_at` | datetime | 创建时间 |

### Session

| 字段 | 类型 | 说明 |
|------|------|------|
| `id` | string | 会话 ID |
| `user_id` | string | 用户 ID |
| `app_id` | string | App ID |
| `session_type` | string | 类型：`refresh` |
| `scope` | string[] | 权限范围（Plan 的 apps） |
| `revoked` | bool | 是否已撤销 |
| `expires_at` | datetime | 过期时间 |
| `created_at` | datetime | 创建时间 |

---

## 错误码

| HTTP 状态码 | code | 说明 |
|------------|------|------|
| 200 | 0 | 请求成功 |
| 201 | 0 | 创建成功 |
| 400 | 400 | 请求参数错误（含签名/Idempotency-Key 不合法） |
| 401 | 401 | 未认证（Token 无效或过期、Provider 验证失败、未提供 `X-App-ID` / `X-App-Secret`、内部服务 secret 不匹配） |
| 403 | 403 | 无权限（如试图自助订阅付费 Plan、App 已停用） |
| 404 | 404 | 资源不存在 |
| 409 | 409 | 资源冲突（已存在活跃订阅、订单非 pending 等） |
| 429 | 429 | 请求过于频繁 |
| 500 | 500 | 服务器内部错误 |
| 502 | 502 | 渠道上游调用失败（如渠道侧退款 API 拒绝） |
| 503 | 503 | 服务暂不可用（如 DB 不可达） |

---

## 频率限制

> 不同接口挂的鉴权中间件不一样，**先看清鉴权列再对照本表**——「App 接口」一节有完整对照（路径 ↔ 鉴权 ↔ 用途）。本表只列限频策略；鉴权要求以接口章节为准。

| 接口类别 | 限制 | 说明 |
|---------|------|------|
| 公共接口（`/healthz`, `/.well-known/jwks.json`, `/auth/refresh`, `/auth/logout`, `/auth/github/*`, `/auth/google/*`, `/auth/wechat/*`, `/test/login`, `/apps/:id/plans`） | 10 次/秒，突发 20 | 按客户端 IP 限制；`/healthz` 不在 limiter 路径内（最早期注册，绕过 limiter）；`/apps/:id/plans` 公共可访问（无需鉴权）；`/auth/google/*`、`/auth/wechat/*` 与 `/auth/github/*` 共用同一 limiter |
| 内部服务接口（`/apps`, `/apps/:id`, `/apps/:id/provider-token/:channel`, `/admin/*`） | 30 次/秒，突发 60 | 按客户端 IP 限制；要求 `X-App-ID` 头 + `X-App-Secret` 头 |
| 用户态接口（`POST /apps/:id/quote`, `POST /chat`, `/payments/*`, `/refunds/*`） | 30 次/秒，突发 60 | 按客户端 IP 限制；要求 JWT（终端用户身份）。`POST /chat` 为独立桶：10 次/秒，突发 20（每请求消耗模型额度，桶更紧且与其他接口隔离） |
| 用户接口（`/user/*`） | 无显式限制 | 仅要求 JWT |
| 渠道 Webhook（`/webhooks/payment/*`） | 200 次/秒，突发 400 | 走签名校验，不限 IP 业务速率 |

---

## 快速接入清单

- [ ] 获取应用的 `app_id` + `app_secret`（`POST /admin/apps` 响应里 `data.secret`，仅一次性返回，需立即落地）
- [ ] BFF 仅在调用 `GET /apps`、`GET /apps/:id`、`GET /apps/:id/provider-token/:channel` 和所有 `/admin/*` 时带 `X-App-ID` + `X-App-Secret`；`/apps/:id/plans` 与 `/apps/:id/quote` 是公共/用户态接口，无需内部服务鉴权
- [ ] 实现 GitHub OAuth 重定向登录：BFF 302 到 `/auth/github/redirect?app_id=<app_id>&redirect_uri=<回调 URL>`，让浏览器走完 GitHub 授权；回调页从 URL fragment 解析 `token` / `refresh_token` / `user_id` / `has_access`（注意 fragment 不会上行到服务器，BFF 必须前端 JS 解析）
- [ ] （国际版可选）实现 Google OAuth 2.0 登录：BFF 302 到 `/auth/google/redirect?app_id=<app_id>&redirect_uri=<回调 URL>`，回调页从 URL fragment 解析 token，并处理 `error=auth_failed&reason=google_upstream`（仅国际版 App 配置 `oauth_providers.google`）
- [ ] （可选）实现 WeChat OAuth 扫码登录：BFF 302 到 `/auth/wechat/redirect?app_id=<app_id>&redirect_uri=<回调 URL>`，PC 浏览器展示二维码；用户手机微信扫码后在回调页同样从 URL fragment 解析 token；需要识别 fragment 里的 `error=auth_failed&reason=wechat_no_unionid` 并展示对应文案；所有 Yunhou 消费 app 的「网站应用」必须注册在**同一个微信开放平台账号**下才能跨 app unionid 统一
- [ ] 解析响应中的 `subscription.has_access` 字段，判断用户是否有权限访问
- [ ] 如果 `subscription.has_access` 为 `false`，提示用户订阅/升级；过期订阅用保留的 `subscription.plan_id` 渲染续费 CTA
- [ ] 使用 `access_token` 调用用户接口
- [ ] 实现 Token 刷新逻辑，处理 Refresh Token 轮转（每次 refresh 必须使用返回的新 refresh_token，旧 token 立即失效）
- [ ] 获取 JWKS 配置本地 JWT 验证（**必须**，不要每次请求都把 token 回传给 yunhou-users 校验）
- [ ] （可选）接入 Chat：`POST /chat` 携带用户 JWT + `{"messages":[...]}`，按 SSE 解析回复；无订阅用户收到 403，未启用收到 404；需要按会话分组审计时传 `session_id`（详见「Chat 接口」章节）
- [ ] 怀疑 `app_secret` 泄漏时调 `POST /admin/apps/:id/rotate-secret`，旧 secret 立即失效
