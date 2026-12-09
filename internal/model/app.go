package model

import (
	"encoding/json"
	"time"
)

type App struct {
	AppID       string          `db:"app_id" json:"app_id"`
	Name        string          `db:"name" json:"name"`
	Description string          `db:"description" json:"description"`
	Config      json.RawMessage `db:"config" json:"config"`
	IsActive    bool            `db:"is_active" json:"is_active"`
	SecretHash  string          `db:"secret_hash" json:"-"` // bcrypt hash; never serialize (plaintext is returned once at create / rotate time)
	CreatedAt   time.Time       `db:"created_at" json:"created_at"`
	UpdatedAt   time.Time       `db:"updated_at" json:"updated_at"`
}

// AppConfig is the typed shape of apps.config JSONB. New optional provider
// blocks can be added without a DB migration — callers that omit a block get
// nil and Yunhou treats the provider as unconfigured.
type AppConfig struct {
	Brand            *BrandConfig            `json:"brand,omitempty"`
	PaymentProviders *PaymentProvidersConfig `json:"payment_providers,omitempty"`
	OAuthProviders   *OAuthProvidersConfig   `json:"oauth_providers,omitempty"`
}

// BrandConfig carries app-level display strings (e.g. brand name for the
// provider checkout). Operators set these once per app; service layer falls
// back to apps.name when absent so old configs without brand keep working.
type BrandConfig struct {
	Name string `json:"name,omitempty"`
}

type PaymentProvidersConfig struct {
	Paypal    *PaypalConfig    `json:"paypal,omitempty"`
	WeChatPay *WeChatPayConfig `json:"wechat_pay,omitempty"`
}

type PaypalConfig struct {
	ClientID     string                      `json:"client_id"`
	ClientSecret string                      `json:"client_secret"`
	WebhookID    string                      `json:"webhook_id"`
	Mode         string                      `json:"mode"` // "live" | "sandbox"
	Plans        map[string]PaypalPlanConfig `json:"plans"`
}

// PaypalPlanConfig is the per-plan record under paypal.plans. It carries the
// PayPal subscription plan ID plus the cycle info that drives sub_expires_at
// calculation — these must mirror the PayPal dashboard configuration or the
// computed expiry will diverge from what PayPal actually bills.
type PaypalPlanConfig struct {
	PlanID           string `json:"plan_id"`
	TrialDays        int    `json:"trial_days,omitempty"`
	BillingCycleDays int    `json:"billing_cycle_days,omitempty"`
}

// ProviderToken is the response shape for GET /apps/:id/provider-token/:channel.
// Only PayPal is supported; AccessToken + ExpiresIn are populated per response.
type ProviderToken struct {
	Channel     string `json:"channel"`
	AccessToken string `json:"access_token,omitempty"`
	ExpiresIn   int    `json:"expires_in,omitempty"`
}

// OAuthProvidersConfig groups all OAuth providers configured for an app.
// Today GitHub, Google (intl), and WeChat (cn) are supported; the block is
// structured so future providers slot in alongside.
type OAuthProvidersConfig struct {
	GitHub *GitHubOAuthConfig `json:"github,omitempty"`
	Google *GoogleOAuthConfig `json:"google,omitempty"`
	WeChat *WeChatOAuthConfig `json:"wechat,omitempty"`
}

// GoogleOAuthConfig stores the Google OAuth 2.0 Web Application credentials
// Yunhou uses to run the /auth/google/redirect + /auth/google/callback flow on
// behalf of a consumer app (intl deployment). Same boundary contract as the
// GitHub block:
//
//   - ClientID is public — Yunhou echoes it in the Google authorize redirect.
//   - ClientSecret is server-side only. Never returned in any response body.
//   - CallbackURLs is the whitelist the callback handler matches the incoming
//     redirect_uri against.
type GoogleOAuthConfig struct {
	ClientID     string   `json:"client_id"`
	ClientSecret string   `json:"client_secret"`
	CallbackURLs []string `json:"callback_urls"`
}

// GitHubOAuthConfig stores the GitHub OAuth App credentials Yunhou uses to
// run the /auth/github/redirect + /auth/github/callback flow on behalf of a
// consumer app.
//
// Boundary (design doc §"GitHub OAuth boundary"):
//
//   - ClientID is public — Yunhou may echo it back to the BFF (it appears in
//     the redirect URL anyway).
//   - ClientSecret is server-side only. It must NEVER appear in any response
//     body returned to the BFF or end-user; the handler maps ErrAppNotConfigured
//     or similar without surfacing the secret. Stored plaintext on disk
//     because Yunhou needs it to call GitHub's token endpoint — there is no
//     "hash this and never use it again" pattern available.
//   - CallbackURLs is the whitelist the callback handler matches the incoming
//     redirect_uri against. Multiple entries are allowed because a single
//     consumer app may have multiple client surfaces (web, iOS, Android)
//     sharing one GitHub OAuth App. Each callback must match exactly one
//     entry; no prefix or suffix matching.
type GitHubOAuthConfig struct {
	ClientID     string   `json:"client_id"`
	ClientSecret string   `json:"client_secret"`
	CallbackURLs []string `json:"callback_urls"`
}

// WeChatOAuthConfig stores the WeChat Open Platform 网站应用 credentials
// Yunhou uses to run the /auth/wechat/redirect + /auth/wechat/callback
// flow on behalf of a consumer app. Same boundary contract as the GitHub
// block:
//
//   - AppID is the 微信开放平台 网站应用 AppID (public — appears in the
//     authorize URL anyway).
//   - AppSecret is server-side only. Never returned in any response body;
//     the handler maps ErrWeChatNotConfigured without surfacing the secret.
//   - CallbackURLs is the whitelist the callback handler matches the
//     incoming redirect_uri against. Multiple entries allowed (web / iOS /
//     Android sharing one WeChat 网站应用 registration).
//
// All Yunhou consumer apps that want cross-app unionid unification MUST
// register their 网站应用 under the SAME 微信开放平台 account — this is a
// Tencent-side requirement, not enforced in code.
type WeChatOAuthConfig struct {
	AppID        string   `json:"app_id"`
	AppSecret    string   `json:"app_secret"`
	CallbackURLs []string `json:"callback_urls"`
}

// WeChatPayConfig stores the WeChat Pay v3 merchant configuration Yunhou
// uses to drive /webhooks/payment/wechat_pay verification + NATIVE/H5/JSAPI
// order creation. Same boundary as the WeChat OAuth block: never return
// any field below in a response body to the BFF.
//
// The cert / key paths point at merchant-supplied PEM files mounted into
// the runtime container. Mock-mode deployments (WECHAT_PAY_MOCK=1) skip
// the signature verifier entirely and accept plaintext JSON webhooks,
// so neither file needs to exist in dev/staging that haven't been issued
// a real merchant id yet.
//
// PlanMapping lets operators map a yunhou plan id (e.g. "monthly") to a
// per-plan WeChat Pay product code; v1 ships with the unified-order
// plan_code field always set to "" so the mapping is informational until
// A2.c's real client lands.
type WeChatPayConfig struct {
	MchID       string            `json:"mch_id"`                 // 微信支付商户号
	APIv3Key    string            `json:"api_v3_key"`             // 32 bytes; used for HMAC + AES-GCM resource decrypt
	CertPath    string            `json:"cert_path"`              // /keys/wechatpay/apiclient_cert.pem
	KeyPath     string            `json:"key_path"`               // /keys/wechatpay/apiclient_key.pem
	NotifyURL   string            `json:"notify_url"`             // https://api.yunhouai.com/webhooks/payment/wechat_pay
	PlanMapping map[string]string `json:"plan_mapping,omitempty"` // {"monthly": "MONTHLY_PLAN_CODE", ...}
}
