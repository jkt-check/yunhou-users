# Google OAuth Login — Design Spec

**Date:** 2026-12-09
**Status:** Approved
**Branch:** `feat/google-support`
**Worktree:** `.worktrees/google-support`

## 1. Goal & Scope

Add Google OAuth 2.0 / OIDC redirect login (`GET /auth/google/redirect`, `GET /auth/google/callback`) to `yunhou-users` for the **international (`intl`)** deployment only (not deployed to `cn`).

The implementation mirrors the existing GitHub and WeChat OAuth boundary contract:
- Per-app credentials live in `apps.config.oauth_providers.google` (DB JSONB, never exposed to BFFs).
- Reuses `OAUTH_STATE_SECRET` via `util.IssueOAuthState` / `util.VerifyOAuthState` (`(app_id, callback_index)` HMAC binding, 5-minute TTL, nonce replay dedupe).
- Reuses `social_identities` without a DB migration (`migrations/001_init.sql` CHECK constraint already includes `'google'`).
- Reuses `buildCallbackRedirectURL` to deliver `#token=...&refresh_token=...&user_id=...&has_access=...` in the URL fragment.

## 2. Google OAuth 2.0 / OIDC Endpoints

| Step | Method | URL | Notes |
|---|---|---|---|
| 1. Authorize | GET (302) | `https://accounts.google.com/o/oauth2/v2/auth` | `client_id`, `redirect_uri`, `response_type=code`, `scope=openid email profile`, `state`, `prompt=select_account` |
| 2. Token Exchange | POST (form) | `https://oauth2.googleapis.com/token` | `client_id`, `client_secret`, `code`, `redirect_uri`, `grant_type=authorization_code`; `Accept: application/json` |
| 3. UserInfo | GET | `https://openidconnect.googleapis.com/v1/userinfo` | `Authorization: Bearer <access_token>` |

- Google `access_token` is used once to call `/v1/userinfo` and immediately discarded.
- Google `refresh_token` and `id_token` are ignored/discarded (Yunhou manages its own JWT + refresh token rotation).

## 3. Identity & Email-Merge Security Model

- `Provider`: `"google"`
- `ProviderUID`: `"google_" + strings.TrimSpace(payload.Sub)` (empty `sub` is rejected as `ErrGoogleUpstream`).
- **Verified email requirement**: `Email` is populated with `normalizeEmail(payload.Email)` **only when `payload.EmailVerified == true`**. When `email_verified` is false or absent, `Email` is set to `""` so unverified accounts cannot trigger `AuthService.resolveOrCreateUser`'s cross-provider email-merge path.
- `Nickname`: `firstNonEmpty(strings.TrimSpace(payload.Name), strings.TrimSpace(payload.GivenName), verifiedEmail)` — never falls back to an unverified email.
- `AvatarURL`: `strings.TrimSpace(payload.Picture)`.

## 4. Per-App Configuration & Secret Handling

Stored at `apps.config.oauth_providers.google`:

```json
{
  "oauth_providers": {
    "google": {
      "client_id": "1234567890-xxx.apps.googleusercontent.com",
      "client_secret": "GOCSPX-...",
      "callback_urls": [
        "https://app.example.com/auth/google/callback"
      ]
    }
  }
}
```

`internal/handler/app.go` enforces the same boundary on `oauth_providers.google` as on GitHub/WeChat:
1. `redactAppConfigSecrets`: masks `client_secret` as `"***"` in GET responses.
2. `restoreMaskedAppConfigSecrets`: preserves stored `client_secret` when PATCH receives `"***"` (or returns 400 if no stored secret exists).
3. `rejectMaskedSentinelAtCreate`: rejects `"***"` on CreateApp.
4. `validateGoogleOAuthConfig`: requires non-empty `client_id`, `client_secret`, non-empty `callback_urls` with `isAcceptableCallbackURL` entries and no duplicates.

## 5. Error Handling Matrix

| Scenario | Handler Response |
|---|---|
| Missing `app_id` / `redirect_uri` on `/redirect` | 400 JSON `{"code":400,"message":"..."}` |
| App not found or inactive | 404 JSON `{"code":404,"message":"app not found"}` |
| `oauth_providers.google` missing | 404 JSON `{"code":404,"message":"google login not configured"}` |
| `redirect_uri` not in `callback_urls` | 400 JSON `{"code":400,"message":"redirect_uri not in callback_urls whitelist"}` |
| `?error=...` on `/callback` with valid state + app | 302 to BFF `redirect_uri#error=<err>&error_description=<desc>` |
| `?error=...` on `/callback` with missing/invalid state | 400 JSON `{"code":400,"message":"authorization failed"}` (no untrusted error reflection) |
| Missing `app_id` / `code` / `state` on `/callback` | 400 JSON |
| Invalid / expired / replayed `state` | 400 JSON `{"code":400,"message":"invalid state"}` |
| `ExchangeCode` / `FetchGoogleProfile` `ErrGoogleUpstream` | 302 to BFF `redirect_uri#error=auth_failed&reason=google_upstream` |
| Expected `AuthService` error (`ErrUserSuspended`, `ErrAppInactive`, etc.) | 302 to BFF `redirect_uri#error=auth_failed&reason=<mapped>` |
| Unexpected internal error | 500 JSON |

## 6. PostHog `intl` Analytics

Both `"github"` and `"google"` belong to the `intl` surface (`isIntlAuthProvider` in `internal/service/auth.go`):
- New user (`isNew == true`): emits `signup_completed` (`region: "intl"`, `auth_provider: "google"` or `"github"`) and `trial_started` (`region: "intl"`).
- Email-merge login (`isNew == false`) and existing identity logins: emit neither event.
- WeChat (`"wechat"`) remains `cn`-only and emits zero events.

## 7. File Map

- `internal/model/app.go`, `internal/model/app_test.go`: `GoogleOAuthConfig` in `OAuthProvidersConfig`.
- `internal/service/google_oauth.go`, `internal/service/google_oauth_test.go`: `GoogleOAuthService`.
- `internal/service/auth.go`, `internal/service/auth_analytics_test.go`: `isIntlAuthProvider` + dynamic `auth_provider`.
- `internal/handler/app.go`, `internal/handler/app_config_sentinel_test.go`, `internal/handler/handler_test.go`: redaction, sentinel preservation, validation.
- `internal/handler/auth.go`, `internal/handler/auth_google.go`, `internal/handler/auth_google_test.go`: `/auth/google/redirect`, `/auth/google/callback`, `authErrReason`.
- `internal/router/router.go`, `cmd/server/main.go`, `internal/router/router_test.go`, `internal/router/route_inventory_test.go`: route wiring.
- `tests/e2e/*`, `tests/integration/integration_test.go`: `router.Setup` call sites + `TestE2E_GoogleOAuth_RedirectToCallback`.
- `CLAUDE.md`, `docs/api-integration-guide.md`: documentation updates.

## 8. Operator Setup Checklist (Out-of-Repo)

1. Google Cloud Console (Google Auth Platform): configure External consent screen (`openid`, `email`, `profile`), add Test users for staging or Publish App for prod.
2. Create Web Application OAuth Client ID and record `client_id` + `client_secret`; register exact BFF callback URLs in Authorized redirect URIs.
3. `PATCH /admin/apps/:id` to populate `config.oauth_providers.google`.
4. Update BFF login button / callback forwarding and register `GET /auth/google/redirect` + `GET /auth/google/callback` in dashboard's `endpoint-catalog.json`.
