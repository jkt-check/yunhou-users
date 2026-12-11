package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/yunhou/users/internal/analytics"
	"github.com/yunhou/users/internal/inference/credentials"
	"github.com/yunhou/users/internal/inference/providers/connector"
	"github.com/yunhou/users/internal/llm"
)

// Config holds all runtime configuration. Required fields are validated
// in Validate(); Load() only reads from the environment.
type Config struct {
	Port        string
	DatabaseURL string
	RSAPrivate  string
	RSAPublic   string

	// OAuthStateSecret signs the state parameter on the GitHub OAuth
	// redirect flow (CSRF + replay + open-redirect defence). Required at
	// startup — operators who don't enable GitHub login can set it to any
	// non-empty value (the handler returns 404 when no apps carry the
	// github provider config, regardless of the secret).
	OAuthStateSecret string

	// WeChatOAuthMock short-circuits the WeChat OAuth redirect + callback
	// handlers. When true, /auth/wechat/redirect returns a redirect to
	// the BFF with code=mock-code&state=<real HMAC state> (no upstream
	// call to open.weixin.qq.com), and /auth/wechat/callback constructs
	// a fixed ProviderUserInfo (wechat_mock-unionid-001) instead of
	// exchanging the code with WeChat. Used by dev/staging environments
	// that don't have a registered 网站应用 yet, and by the e2e suite.
	// Real WeChat apps MUST leave this false — Validate() hard-fails when
	// it combines with a production APP_ENV or a fully-populated real
	// WeChat Pay credential tuple.
	WeChatOAuthMock bool

	// WeChatPayMock short-circuits the WeChat Pay v3 webhook signature
	// verification + AES-GCM resource decryption. When true,
	// /webhooks/payment/wechat_pay accepts a plaintext JSON body (no
	// HMAC match required, no resource block to decrypt) so e2e suites
	// and dev environments can drive the order-paid → subscription
	// activated flow without a registered merchant. Pair with the
	// mock-mode NATIVE UnifiedOrder in internal/billing/wechat/.
	// Production MUST leave this false — Validate() hard-fails when it
	// combines with a production APP_ENV, PAYPAL_ENV=live, or a full set
	// of real WeChat Pay credentials.
	WeChatPayMock bool

	// PaypalL3E2EMode gates the dev-only POST /test/login endpoint (route
	// registration in router.Setup + check inside the handler). It mints
	// real JWTs for arbitrary emails with no OAuth, so Validate()
	// hard-fails when it combines with a production APP_ENV, PAYPAL_ENV=live,
	// or configured real PayPal client credentials.
	PaypalL3E2EMode bool

	// WeChatPayMchID is the 微信支付商户号. Required when WeChatPayMock
	// is false (production); ignored otherwise. Per-app overrides live
	// in apps.config.payment_providers.wechat_pay.mch_id — this top-level
	// field is the server-wide fallback for deployments that haven't
	// registered multiple merchants yet.
	WeChatPayMchID string
	// WeChatPayAppID is the WeChat Open Platform 网站应用 appid — required
	// in the v3 NATIVE request body alongside `mchid`. Real mode only;
	// ignored in mock mode.
	WeChatPayAppID string
	// WeChatPayMchPrivateKeyPath is the path to the merchant's RSA
	// private key (PKCS#1 or PKCS#8 PEM). Required for the outbound
	// signing path — every native/JSAPI/etc. UnifiedOrder request is
	// signed with this key. Real mode only; ignored in mock mode.
	WeChatPayMchPrivateKeyPath string
	// WeChatPayMchCertPath is the path to the merchant's X.509
	// certificate (PEM). The cert's serial number is extracted at startup
	// (as UPPERCASE HEX, the WeChat-required serial_no format) and put in
	// the outbound Authorization header — WeChat uses it to look up the
	// merchant's public key for verifying our request signature. Real
	// mode only; ignored in mock mode.
	WeChatPayMchCertPath string
	// WeChatPayNotifyURL is the public callback URL
	// (e.g. https://host/webhooks/payment/wechat_pay) passed to
	// UnifiedOrder so WeChat knows where to POST async payment
	// notifications. Real mode only; ignored in mock mode.
	WeChatPayNotifyURL string

	// GitHubClientID/Secret are reserved for a future OAuth redirect flow.
	// They are not used by the current direct-login implementation but kept
	// in the env so operators can pre-provision credentials.
	GitHubClientID     string
	GitHubClientSecret string

	JWTAccessTTL  time.Duration
	JWTRefreshTTL time.Duration

	// Relay(远程控制 WS 中继;RELAY_TICKET_SECRET 为空 = 整体禁用)
	RelayTicketSecret     string
	RelayTicketSecretPrev string   // 轮换期旧 secret,校验时一并接受
	RelayAllowedOrigins   []string // 浏览器 Origin 白名单(host 或 origin 形式)
	RelayWSURL            string   // 可选:覆盖 /relay/ticket 返回的 ws_url(空 = 按请求 Host 推导)
	AppEnv                string   // metrics env label + mock/backdoor production gate; default "prod" (see IsProductionEnv)

	// DashboardAppIDs is the allowlist of app IDs permitted to use the
	// dashboard 运营 surface (/admin/ops/metrics, /admin/users/* — user
	// search returning email PII and VIP write endpoints). Sourced from
	// DASHBOARD_APP_IDS (comma-separated). Fail closed: cmd/server refuses
	// to start when the list is empty (a loud startup failure is easier to
	// diagnose than a dashboard silently 403ing for deploy-history
	// reasons), and middleware.DashboardAllowlist denies every app when
	// the list is empty as defence in depth for callers that mount the
	// router without main's startup gate (audit I-2). Enforcement lives on
	// the router's dashboard group.
	DashboardAppIDs []string

	// Payment channel webhook secrets. Loaded but not strictly required
	// at startup — if a channel's secret is empty, webhooks for that channel
	// return 404 (signature verifier is nil for that channel). Operators
	// who don't accept a particular channel can leave its secret blank.
	// WECHAT_PAY_API_V3_KEY must be exactly 32 bytes when set (and a
	// non-empty value is required whenever WECHAT_PAY_MCH_ID is set in
	// real mode — see Validate).
	StripeWebhookSecret string
	WeChatAPIv3Key      string // 32 bytes, used for both signature + AES-GCM resource decrypt
	AlipayPublicKeyPath string

	// PayPal sandbox + live both loaded; PaypalEnv selects which is active.
	// Empty webhook ID for the active env → channel returns 404 for that env.
	PaypalEnv              string // "sandbox" | "live"
	PaypalWebhookIDSandbox string
	PaypalWebhookIDLive    string
	PaypalAPIBaseSandbox   string // default https://api-m.sandbox.paypal.com
	PaypalAPIBaseLive      string // default https://api-m.paypal.com
	// Client credentials for the webhook-signature verifier's OAuth token
	// fetch (verify-webhook-signature requires a Bearer token). Must match
	// the active PaypalEnv: sandbox pair on staging, live pair on prod.
	// Empty → verifier calls PayPal unauthenticated (legacy behavior) and
	// every delivery 401s — main.go warns loudly at startup.
	PaypalClientID     string
	PaypalClientSecret string

	// Paddle Billing:sandbox + live 共用一套变量,PaddleEnv 选择环境。
	// 空 PaddleEnv = 渠道未启用(webhook 404、下单拒绝)。PADDLE_MOCK=1
	// 时全部凭据可空(mock 只查签名头存在性 + 时间窗,客户端返回 canned 值,
	// 与 WECHAT_PAY_MOCK 同款语义,仅允许非生产 APP_ENV)。
	PaddleEnv           string // "" | "sandbox" | "live"
	PaddleAPIKey        string
	PaddleWebhookSecret string
	// PaddleClientToken is the Paddle.js client-side token. Safe to hand to
	// the BFF — it only authorizes opening checkouts / previewing prices.
	// Echoed in orders.provider_intent.client_token for overlay checkouts.
	PaddleClientToken string
	PaddleMock        bool
	// PaddlePricesJSON is the raw PADDLE_PRICES_JSON env (plan_id → Paddle
	// price_id map); Validate parses it into PaddlePrices. Empty = paddle
	// orders refused at runtime (ErrPaddlePriceNotConfigured).
	PaddlePricesJSON string
	PaddlePrices     map[string]string
	// Historical Paddle price ID → plan ID mappings are used only by webhooks.
	PaddleLegacyPricePlansJSON string
	PaddleLegacyPricePlans     map[string]string

	// Order expiry: how long a pending order is valid before the sweeper
	// flips it to 'expired'. Default 30 min per design doc §"v1 decisions".
	OrderExpiryDuration time.Duration
	// Sweeper interval: how often the in-process goroutine runs. Default 1 min.
	SweeperInterval time.Duration

	// UsageTokenBucketSize is the deployment-wide kaya token-usage bucket
	// granularity (usage-stats.md §3.1): "hour" (default) or "day". Clients
	// discover it via GET /user/usage/tokens/coverage; mismatched uploads are
	// rejected with bucket_size_mismatch and every read query pins
	// bucket_size = this value (§6 防双计 MUST-2). Changing hour↔day requires
	// the one-shot purge/migration runbook — old buckets never re-enter reads.
	UsageTokenBucketSize string
	// UsageTokenRetentionDays is the cloud retention window for
	// usage_token_buckets (default 180, aligned with the client-local
	// ~/.kaya/usage rolling window; §4.9). The in-process retention sweeper
	// deletes older buckets and tombstones daily.
	UsageTokenRetentionDays int
	// UsageTokenExportMaxRows is the per-request row cap for
	// GET /user/usage/tokens/export (usage-stats.md v1.2 §4.6; the contract
	// calls the deployment knob EXPORT_MAX_ROWS, here prefixed per the
	// USAGE_TOKEN_* family). Default 500,000. Over-cap exports are
	// fail-closed (400 export_too_large) unless the client explicitly passes
	// allow_truncated=true. Must be positive.
	UsageTokenExportMaxRows int

	// PlanAmountOverrideJSON is the (plan_id → amount-yuan) override map
	// parsed once at boot by internal/service/price_override.go. When
	// non-empty, QuoteService.Get() and PaymentService.CreateOrder()
	// replace plans.price with the override value at runtime — letting
	// dev/staging environments drive payment flows at "fake" amounts
	// without dirtying the canonical plans row or writing a per-stage
	// migration. Empty by default; format `{"monthly":0.01,"yearly":0.1}`.
	// Surface here only so operators see it in the loaded-config log;
	// the value itself is read by service.ReloadOverrideFromEnv().
	PlanAmountOverrideJSON string

	// DeepSeekAPIKey enables the POST /chat endpoint (ChatService). Empty =
	// chat not enabled (the route returns 404, mirroring how empty webhook
	// secrets disable their channels). The key belongs to yunhou — consumer
	// apps like kaya never see it; they call /chat with a user JWT and the
	// server proxies to DeepSeek with this key.
	DeepSeekAPIKey string
	// DeepSeekBaseURL is the OpenAI-compatible API origin. The service
	// appends /chat/completions. Default https://api.deepseek.com.
	DeepSeekBaseURL string
	// DeepSeekModel is the model name sent in the upstream chat.completions
	// body (e.g. deepseek-v4-flash). Default "deepseek-v4-flash".
	DeepSeekModel string

	// PostHogProjectToken enables the M2 server-side analytics emitter
	// (signup_completed / trial_started). Empty = analytics disabled (the
	// emitter no-ops and makes zero HTTP requests — same posture as
	// DeepSeekAPIKey). Server-side only; consumer apps never see it.
	PostHogProjectToken string
	// PostHogHost is the capture API origin. Default
	// https://us.i.posthog.com.
	PostHogHost string
	// LLMProvidersJSON is the multi-model catalog (providers + logical
	// models) as one JSON object, parsed and validated by llm.ParseCatalog
	// as the /chat runtime catalog (takes precedence over the legacy
	// DEEPSEEK_* triple; when empty those envs synthesize a one-model
	// catalog, back-compat). Invalid JSON fails startup loudly.
	// See docs/api-integration-guide.md. NOTE: this var is /chat-only —
	// the inference catalog env import reads INFERENCE_CATALOG_JSON
	// instead (the two schemas are incompatible; sharing one var made any
	// /chat catalog crash boot on the inference import's stricter schema).
	LLMProvidersJSON string
	// ChatLogPath is the file for chat access logs (one JSON line per
	// request: user_id, session_id, input messages, output text, status,
	// duration). Empty = chat access logging disabled (the /chat endpoint
	// still works, only the audit trail is skipped).
	ChatLogPath string

	// InferenceCredentialKeys is the deployment-secret key material for
	// the upstream-credential vault (AEAD). Format:
	//   1:64hexchars,2:64hexchars
	// Highest version = current encryption key; earlier versions stay for
	// decrypting old ciphertext. Injected from the deployment secret store
	// only — never committed, never logged. Empty = credential management
	// endpoints fail closed until key material is configured.
	InferenceCredentialKeys string
	// InferenceUpstreamAllowlist lists CIDRs (10.0.0.0/8, fd00::/8) and/or
	// exact hostnames that may be used as upstream deployment targets even
	// though they are not globally routable (self-hosted intranet
	// deployments, 设计 §5). Empty = only globally routable targets.
	InferenceUpstreamAllowlist []string
	// InferenceAccountRPM is the global per-billing-account requests-per-
	// minute limit (Task 4). It is enforced in the BUSINESS ADMISSION
	// together with the selected entitlement policy's RPM limit and the
	// customer Key's rpm_limit — all three are hard limits that must hold
	// simultaneously, counted in PostgreSQL (rolling 60s window, shared by
	// every instance, across Keys and across /chat and /v1). 0 disables the
	// account-level limit (the counter is still kept, so enabling it later
	// never resets the minute).
	InferenceAccountRPM int

	// InferenceKayaChatGateway is the /chat 迁移开关 (Task 8): when true,
	// POST /chat and GET /chat/models are served by the inference gateway
	// facade (JWT → principal → entitlement → quota → routing) instead of
	// the legacy DeepSeek passthrough. Default false = 旧行为直通 (legacy
	// passthrough, no entitlement gate).
	InferenceKayaChatGateway bool
	// KayaChatModel is the public inference model id the /chat facade
	// applies when the client sends no model (旧无 model 默认). Required
	// when InferenceKayaChatGateway is on.
	KayaChatModel string

	// InferenceCatalogJSON is the inference catalog env import payload
	// (EnvCatalog schema, see internal/inference/catalog/import.go): ONE
	// explicit idempotent import at boot (基线报告差距 1) — entities
	// missing from the database are inserted as DRAFT, anything already
	// present is left untouched, and the inference runtime truth is the
	// published DB revision, never this env. Empty = no import. This is a
	// different schema from LLM_PROVIDERS_JSON (the /chat catalog); the
	// two were split after sharing one var made every /chat catalog config
	// fatal at boot.
	InferenceCatalogJSON string

	// InferenceLifecycleEnforce switches the gateway's non-active-model
	// lifecycle gate from observe (log + alert only, 默认) to enforce
	// (retired/draft 直达 → 403 model_not_allowed). 观察期排查确认影响面
	// 可控前不得开启 (安全审查 I-6, 见 gateway/lifecycle_gate.go)。
	InferenceLifecycleEnforce bool

	// Settlement recovery worker (Task 9): pass interval, per-pass batch
	// cap, staleness grace (must exceed the 15s settlement deadline so live
	// requests are never swept), and the reconciliation evidence window.
	// Defaults: 30s / 100 / 15m / 24h. Grace floor (12m) enforced by
	// Validate: it must exceed the worst LIVE request phase (deployment
	// RequestTimeout default 10min; nginx SSE relay 700s; settlement 15s),
	// otherwise the sweep settles live long requests at their full hold.
	InferenceRecoveryInterval       time.Duration
	InferenceRecoveryBatch          int
	InferenceRecoveryGrace          time.Duration
	InferenceReconciliationDeadline time.Duration
	// Task 10: entitlement-sync worker (outbox consumer for payment→
	// entitlement grants). Defaults: 2s / 100 / 10min backoff cap.
	InferenceEntitlementSyncInterval time.Duration
	InferenceEntitlementSyncBatch    int

	// InferenceOAuthConnectorsJSON is the upstream OAuth connector registry
	// (Task 12): a JSON array of vendor specs (key, authorize/token/revoke/
	// models/quota endpoints, client_id/secret, scopes, redirect_url, pkce).
	// Deployment secret material (client_secret) lives here only — never in
	// the DB, never logged. Empty = OAuth authorization endpoints reject
	// every connector key as unknown.
	// 注意：与社交登录（GitHub/WeChat OAuth）完全无关，互不复用配置。
	InferenceOAuthConnectorsJSON string
	// Credential-refresh worker (Task 12): proactive OAuth token rotation.
	// Defaults: 60s / 50 per pass / refresh 5min before expiry.
	InferenceCredentialRefreshInterval time.Duration
	InferenceCredentialRefreshBatch    int
	InferenceCredentialRefreshSkew     time.Duration
	// Upstream-health worker (Task 12): account probes + quota observation.
	// Defaults: 60s / 100 per pass / 5min cooldown before re-probe.
	InferenceUpstreamHealthInterval time.Duration
	InferenceUpstreamHealthBatch    int
	InferenceUpstreamHealthCooldown time.Duration
}

// Load reads configuration from process env vars. Defaults match the values
// documented in README.md and .env.example.
func Load() *Config {
	return &Config{
		Port:        envOr("PORT", "8080"),
		DatabaseURL: envOr("DATABASE_URL", "postgres://localhost/yunhou_users?sslmode=disable"),
		RSAPrivate:  envOr("RSA_PRIVATE_KEY_PATH", "keys/private.pem"),
		RSAPublic:   envOr("RSA_PUBLIC_KEY_PATH", "keys/public.pem"),

		OAuthStateSecret:           os.Getenv("OAUTH_STATE_SECRET"),
		GitHubClientID:             os.Getenv("GITHUB_CLIENT_ID"),
		GitHubClientSecret:         os.Getenv("GITHUB_CLIENT_SECRET"),
		WeChatOAuthMock:            os.Getenv("WECHAT_OAUTH_MOCK") == "1",
		WeChatPayMock:              os.Getenv("WECHAT_PAY_MOCK") == "1",
		PaypalL3E2EMode:            os.Getenv("PAYPAL_L3_E2E_MODE") == "1",
		WeChatPayMchID:             os.Getenv("WECHAT_PAY_MCH_ID"),
		WeChatPayAppID:             os.Getenv("WECHAT_PAY_APP_ID"),
		WeChatPayMchPrivateKeyPath: os.Getenv("WECHAT_PAY_MCH_PRIVATE_KEY_PATH"),
		WeChatPayMchCertPath:       os.Getenv("WECHAT_PAY_MCH_CERT_PATH"),
		WeChatPayNotifyURL:         os.Getenv("WECHAT_PAY_NOTIFY_URL"),

		JWTAccessTTL:  parseDurationOr(envOr("JWT_ACCESS_TTL", "15m"), 15*time.Minute),
		JWTRefreshTTL: parseDurationOr(envOr("JWT_REFRESH_TTL", "168h"), 168*time.Hour),

		RelayTicketSecret:     os.Getenv("RELAY_TICKET_SECRET"),
		RelayTicketSecretPrev: os.Getenv("RELAY_TICKET_SECRET_PREVIOUS"),
		RelayAllowedOrigins:   splitCSV(os.Getenv("RELAY_ALLOWED_ORIGINS")),
		RelayWSURL:            os.Getenv("RELAY_WS_URL"),
		AppEnv:                envOr("APP_ENV", "prod"),

		DashboardAppIDs: splitCSV(os.Getenv("DASHBOARD_APP_IDS")),

		StripeWebhookSecret: os.Getenv("STRIPE_WEBHOOK_SECRET"),
		WeChatAPIv3Key:      os.Getenv("WECHAT_PAY_API_V3_KEY"),
		AlipayPublicKeyPath: os.Getenv("ALIPAY_PUBLIC_KEY_PATH"),

		PaypalEnv:              envOr("PAYPAL_ENV", ""),
		PaypalWebhookIDSandbox: os.Getenv("PAYPAL_WEBHOOK_ID_SANDBOX"),
		PaypalWebhookIDLive:    os.Getenv("PAYPAL_WEBHOOK_ID_LIVE"),
		PaypalAPIBaseSandbox:   envOr("PAYPAL_API_BASE_SANDBOX", "https://api-m.sandbox.paypal.com"),
		PaypalAPIBaseLive:      envOr("PAYPAL_API_BASE_LIVE", "https://api-m.paypal.com"),
		PaypalClientID:         os.Getenv("PAYPAL_CLIENT_ID"),
		PaypalClientSecret:     os.Getenv("PAYPAL_CLIENT_SECRET"),

		PaddleEnv:                  envOr("PADDLE_ENV", ""),
		PaddleAPIKey:               os.Getenv("PADDLE_API_KEY"),
		PaddleWebhookSecret:        os.Getenv("PADDLE_WEBHOOK_SECRET"),
		PaddleClientToken:          os.Getenv("PADDLE_CLIENT_TOKEN"),
		PaddleMock:                 os.Getenv("PADDLE_MOCK") == "1",
		PaddlePricesJSON:           os.Getenv("PADDLE_PRICES_JSON"),
		PaddleLegacyPricePlansJSON: os.Getenv("PADDLE_LEGACY_PRICE_PLANS_JSON"),

		OrderExpiryDuration: parseDurationOr(envOr("ORDER_EXPIRY_DURATION", "30m"), 30*time.Minute),
		SweeperInterval:     parseDurationOr(envOr("SWEEPER_INTERVAL", "1m"), 1*time.Minute),

		UsageTokenBucketSize:    envOr("USAGE_TOKEN_BUCKET_SIZE", "hour"),
		UsageTokenRetentionDays: parseIntOr(envOr("USAGE_TOKEN_RETENTION_DAYS", "180"), 180),
		UsageTokenExportMaxRows: parseIntOr(envOr("USAGE_TOKEN_EXPORT_MAX_ROWS", "500000"), 500000),

		PlanAmountOverrideJSON: os.Getenv("PLAN_AMOUNT_OVERRIDE_JSON"),

		DeepSeekAPIKey:  os.Getenv("DEEPSEEK_API_KEY"),
		DeepSeekBaseURL: envOr("DEEPSEEK_BASE_URL", "https://api.deepseek.com"),
		DeepSeekModel:   envOr("DEEPSEEK_MODEL", "deepseek-v4-flash"),

		PostHogProjectToken: os.Getenv("POSTHOG_PROJECT_TOKEN"),
		PostHogHost:         envOr("POSTHOG_HOST", analytics.DefaultHost),
		ChatLogPath:         os.Getenv("CHAT_LOG_PATH"),

		LLMProvidersJSON: os.Getenv("LLM_PROVIDERS_JSON"),

		InferenceCredentialKeys:    os.Getenv("INFERENCE_CREDENTIAL_KEYS"),
		InferenceUpstreamAllowlist: splitCSV(os.Getenv("INFERENCE_UPSTREAM_ALLOWLIST")),
		InferenceAccountRPM:        parseIntOr(envOr("INFERENCE_ACCOUNT_RPM", "120"), 120),
		InferenceKayaChatGateway:   os.Getenv("INFERENCE_KAYA_CHAT_GATEWAY") == "1",
		KayaChatModel:              os.Getenv("KAYA_CHAT_MODEL"),
		InferenceCatalogJSON:       os.Getenv("INFERENCE_CATALOG_JSON"),
		InferenceLifecycleEnforce:  os.Getenv("INFERENCE_LIFECYCLE_ENFORCE") == "1",

		InferenceRecoveryInterval:        parseDurationOr(envOr("INFERENCE_RECOVERY_INTERVAL", "30s"), 30*time.Second),
		InferenceRecoveryBatch:           parseIntOr(envOr("INFERENCE_RECOVERY_BATCH", "100"), 100),
		InferenceRecoveryGrace:           parseDurationOr(envOr("INFERENCE_RECOVERY_GRACE", "15m"), 15*time.Minute),
		InferenceReconciliationDeadline:  parseDurationOr(envOr("INFERENCE_RECONCILIATION_DEADLINE", "24h"), 24*time.Hour),
		InferenceEntitlementSyncInterval: parseDurationOr(envOr("INFERENCE_ENTITLEMENT_SYNC_INTERVAL", "2s"), 2*time.Second),
		InferenceEntitlementSyncBatch:    parseIntOr(envOr("INFERENCE_ENTITLEMENT_SYNC_BATCH", "100"), 100),

		InferenceOAuthConnectorsJSON:       os.Getenv("INFERENCE_OAUTH_CONNECTORS_JSON"),
		InferenceCredentialRefreshInterval: parseDurationOr(envOr("INFERENCE_CREDENTIAL_REFRESH_INTERVAL", "60s"), 60*time.Second),
		InferenceCredentialRefreshBatch:    parseIntOr(envOr("INFERENCE_CREDENTIAL_REFRESH_BATCH", "50"), 50),
		InferenceCredentialRefreshSkew:     parseDurationOr(envOr("INFERENCE_CREDENTIAL_REFRESH_SKEW", "5m"), 5*time.Minute),
		InferenceUpstreamHealthInterval:    parseDurationOr(envOr("INFERENCE_UPSTREAM_HEALTH_INTERVAL", "60s"), 60*time.Second),
		InferenceUpstreamHealthBatch:       parseIntOr(envOr("INFERENCE_UPSTREAM_HEALTH_BATCH", "100"), 100),
		InferenceUpstreamHealthCooldown:    parseDurationOr(envOr("INFERENCE_UPSTREAM_HEALTH_COOLDOWN", "5m"), 5*time.Minute),
	}
}

// nonProductionEnvs lists the ONLY APP_ENV values under which the
// mock/backdoor switches (PAYPAL_L3_E2E_MODE, WECHAT_PAY_MOCK,
// WECHAT_OAUTH_MOCK) may run. Everything else — "prod", "production",
// "", and any unrecognized string — is treated as production. Fail closed
// on unknown values so a typo'd env can never silently arm a bypass.
var nonProductionEnvs = map[string]bool{
	"dev":         true,
	"development": true,
	"staging":     true,
	"test":        true,
	"local":       true,
	"e2e":         true,
}

// IsProductionEnv reports whether an APP_ENV value denotes production for
// the purpose of gating mock/backdoor switches. Load() defaults APP_ENV to
// "prod", so an unset variable lands here as production (fail closed).
func IsProductionEnv(appEnv string) bool {
	return !nonProductionEnvs[strings.ToLower(strings.TrimSpace(appEnv))]
}

// dbURLDisablesTLSForRemoteHost reports whether the DSN explicitly disables
// TLS for a database whose traffic leaves the machine. Two host shapes are
// exempt as same-machine trust surfaces:
//
//   - loopback（localhost / 127.0.0.1 / ::1）——本机 PG、本机端口转发隧道。
//   - 单标签主机名（无 "."，如 compose 服务名 "postgres"）——公网 DNS 不
//     存在单标签主机名，它只能经 docker 内嵌 DNS 解析到同机 compose 网络
//     里的容器（compose 单机网络不出宿主机），信任面与 loopback 等同。
//
// 明确不豁免的两类：
//
//   - 私有网段 IP 字面量（10/8、172.16/12、192.168/16 等）——可能是跨机器
//     的 LAN DB，明文仍可被同网段嗅探；
//   - 多标签域名（db.internal、db.example.com）——可能是真实远端。
//
// Unparseable DSNs return false — they fail elsewhere with a clearer error.
func dbURLDisablesTLSForRemoteHost(dsn string) bool {
	host, sslDisabled := parseDBHostAndSSLMode(dsn)
	if !sslDisabled || host == "" {
		return false
	}
	// Unix socket 路径（keyword 形 host=/var/run/... 或 query 形
	// host=/tmp/...）——本机 IPC，无可嗅探面。
	if strings.HasPrefix(host, "/") {
		return false
	}
	if ip := net.ParseIP(host); ip != nil {
		return !ip.IsLoopback()
	}
	// 非 IP 字面量：单标签 = docker/compose 服务名（豁免），多标签 = 可能
	// 真实远端（要求 TLS）。
	return strings.Contains(host, ".")
}

// parseDBHostAndSSLMode extracts the effective host and whether TLS is
// explicitly disabled from the DSN shapes lib/pq accepts:
//
//   - URL 形式：postgres://[user[:pass]@]host[:port]/db?sslmode=disable
//     （含 host 进 query 的变体 postgres:///db?host=x&sslmode=disable）
//   - keyword 形式：host=x dbname=y sslmode=disable（lib/pq 同样接受）
//
// 只按 URL 解析会漏掉 keyword 形式（Hostname()=="" 直接被豁免），而守卫
// 的目的恰恰是抓误配置——DSN 格式选择本身就是误配置面。
func parseDBHostAndSSLMode(dsn string) (host string, sslDisabled bool) {
	if strings.Contains(dsn, "://") {
		u, err := url.Parse(dsn)
		if err != nil {
			return "", false
		}
		host = u.Hostname()
		if host == "" {
			host = u.Query().Get("host")
		}
		return strings.ToLower(host), strings.EqualFold(u.Query().Get("sslmode"), "disable")
	}
	// keyword 形式：lib/pq 语法（空白分隔 key=value，值可单引号包裹并含
	// 空格/转义）。解析失败（不是 keyword 形）返回空——无法识别的 DSN 交
	// 给 lib/pq 自身报错，守卫 fail-open 不误伤。
	kv := parseKeywordDSN(dsn)
	if kv == nil {
		return "", false
	}
	return strings.ToLower(kv["host"]), strings.EqualFold(kv["sslmode"], "disable")
}

// parseKeywordDSN 按 lib/pq 的 keyword DSN 语法切分 key=value：空白分隔，
// 值可用单引号包裹（引号内允许空格，\\ 与 \' 为转义）。strings.Fields 的
// 朴素切分会在 password='a b' 这类带空格引号值上误判整串非法而漏过守卫
// （2026-10 评审轮2 Minor-1），故用引号感知 lexer。返回 nil 表示不是
// keyword 形。
func parseKeywordDSN(dsn string) map[string]string {
	kv := map[string]string{}
	i, n := 0, len(dsn)
	isSep := func(b byte) bool { return b == ' ' || b == '\t' || b == '\n' || b == '\r' }
	for i < n {
		for i < n && isSep(dsn[i]) {
			i++
		}
		if i >= n {
			break
		}
		eq := strings.IndexByte(dsn[i:], '=')
		if eq <= 0 {
			return nil // key 为空或段内无 "="：不是 keyword 形
		}
		key := strings.ToLower(dsn[i : i+eq])
		i += eq + 1
		var val strings.Builder
		if i < n && dsn[i] == '\'' {
			i++
			closed := false
			for i < n && !closed {
				switch dsn[i] {
				case '\\':
					if i+1 >= n {
						return nil
					}
					val.WriteByte(dsn[i+1])
					i += 2
				case '\'':
					closed = true
					i++
				default:
					val.WriteByte(dsn[i])
					i++
				}
			}
			if !closed {
				return nil
			}
			// 引号闭合后必须紧跟分隔空白或结尾
			if i < n && !isSep(dsn[i]) {
				return nil
			}
		} else {
			start := i
			for i < n && !isSep(dsn[i]) {
				i++
			}
			val.WriteString(dsn[start:i])
		}
		kv[key] = val.String()
	}
	if len(kv) == 0 {
		return nil
	}
	return kv
}

// hasFullRealWeChatPayCredentials mirrors the six-field all-or-none real
// WeChat Pay credential tuple validated in Validate().
func (c *Config) hasFullRealWeChatPayCredentials() bool {
	return c.WeChatPayMchID != "" && c.WeChatAPIv3Key != "" &&
		c.WeChatPayAppID != "" && c.WeChatPayMchPrivateKeyPath != "" &&
		c.WeChatPayMchCertPath != "" && c.WeChatPayNotifyURL != ""
}

// Validate enforces required fields and reasonable bounds. Call once at
// startup so misconfiguration fails fast instead of surfacing as 500s at
// first request.
func (c *Config) Validate() error {
	if c.DatabaseURL == "" {
		return errors.New("DATABASE_URL is required")
	}
	if c.RSAPrivate == "" || c.RSAPublic == "" {
		return errors.New("RSA_PRIVATE_KEY_PATH and RSA_PUBLIC_KEY_PATH are required")
	}
	if c.JWTAccessTTL <= 0 {
		return errors.New("JWT_ACCESS_TTL must be a positive duration")
	}
	if c.JWTRefreshTTL <= c.JWTAccessTTL {
		return errors.New("JWT_REFRESH_TTL must be strictly greater than JWT_ACCESS_TTL")
	}
	if c.JWTRefreshTTL > 365*24*time.Hour {
		return errors.New("JWT_REFRESH_TTL must be at most 365 days")
	}
	if c.OrderExpiryDuration <= 0 {
		return errors.New("ORDER_EXPIRY_DURATION must be a positive duration")
	}
	if c.SweeperInterval <= 0 {
		return errors.New("SWEEPER_INTERVAL must be a positive duration")
	}
	if c.SweeperInterval >= c.OrderExpiryDuration {
		return errors.New("SWEEPER_INTERVAL must be strictly less than ORDER_EXPIRY_DURATION")
	}
	// kaya token 用量统计（usage-stats.md §3.1/§4.9）：bucket_size 是部署级
	// 固定值，只接受 hour|day；retention 必须为正（0/负数会让保留期
	// sweeper 清光全表或摄入把一切都判 too_old）。
	if c.UsageTokenBucketSize != "hour" && c.UsageTokenBucketSize != "day" {
		return fmt.Errorf("USAGE_TOKEN_BUCKET_SIZE must be hour or day, got %q", c.UsageTokenBucketSize)
	}
	if c.UsageTokenRetentionDays <= 0 {
		return errors.New("USAGE_TOKEN_RETENTION_DAYS must be a positive integer")
	}
	// v1.2 §4.6：导出行数上限（契约名 EXPORT_MAX_ROWS）。0/负数会让一切
	// 导出都撞 export_too_large。
	if c.UsageTokenExportMaxRows <= 0 {
		return errors.New("USAGE_TOKEN_EXPORT_MAX_ROWS must be a positive integer")
	}
	if c.OAuthStateSecret == "" {
		return errors.New("OAUTH_STATE_SECRET is required")
	}
	// 32 bytes minimum — 1-byte secrets are brute-forceable in
	// microseconds against the HMAC-SHA256 state token. Operators should
	// generate via `openssl rand -hex 32`.
	if len(c.OAuthStateSecret) < 32 {
		return errors.New("OAUTH_STATE_SECRET must be at least 32 characters (use `openssl rand -hex 32`)")
	}
	// RELAY_TICKET_SECRET 为空 = relay 整体禁用,合法;一旦设置即签发
	// HMAC-SHA256 ticket,低于 32 字符的 secret 可被暴力伪造,强度下限
	// 与 OAUTH_STATE_SECRET 一致,生成同样用 `openssl rand -hex 32`。
	if c.RelayTicketSecret != "" && len(c.RelayTicketSecret) < 32 {
		return errors.New("RELAY_TICKET_SECRET must be at least 32 characters (use `openssl rand -hex 32`)")
	}
	// 轮换期旧 secret 与主 secret 同强度下限:校验期它同样签发信任
	// (接受旧 ticket),弱旧 secret 与弱主 secret 一样可被暴力伪造。
	if c.RelayTicketSecretPrev != "" && len(c.RelayTicketSecretPrev) < 32 {
		return errors.New("RELAY_TICKET_SECRET_PREVIOUS must be at least 32 characters (use `openssl rand -hex 32`)")
	}
	// RELAY_WS_URL 为空 = 按请求 Host 推导 ws_url,合法;一旦设置必须是
	// 带 host 的 ws:// 或 wss:// URL —— 填错 scheme(如 https://)或空
	// host 会让客户端拿到永远连不上的地址且无任何报错,比不配置更难排查。
	if c.RelayWSURL != "" {
		u, err := url.Parse(c.RelayWSURL)
		if err != nil || u.Host == "" || (u.Scheme != "ws" && u.Scheme != "wss") {
			return errors.New("RELAY_WS_URL must be a ws:// or wss:// URL with a host")
		}
	}
	// Real-mode WeChat Pay credentials are a six-field all-or-none tuple:
	//   WECHAT_PAY_API_V3_KEY + WECHAT_PAY_MCH_ID  (used for webhook
	//     verification, AES-GCM resource decryption, and to form the
	//     Authorization header scheme value)
	//   WECHAT_PAY_APP_ID                          (NATIVE request body
	//     field "appid")
	//   WECHAT_PAY_MCH_PRIVATE_KEY_PATH            (outbound request
	//     signing key)
	//   WECHAT_PAY_MCH_CERT_PATH                   (cert serial → outbound
	//     Authorization "serial_no")
	//   WECHAT_PAY_NOTIFY_URL                      (outbound body notify_url)
	// The first two cases keep the MCH_ID/APIv3Key error messages explicit;
	// the final case rejects any other partial tuple while allowing all six
	// fields to remain empty when WeChat Pay is not enabled. Mock-mode
	// deployments may leave all six fields empty or partially populated.
	switch {
	case c.WeChatPayMchID == "" && c.WeChatAPIv3Key != "" && !c.WeChatPayMock:
		return errors.New("WECHAT_PAY_MCH_ID is required when WECHAT_PAY_API_V3_KEY is set and WECHAT_PAY_MOCK is not enabled")
	case c.WeChatPayMchID != "" && c.WeChatAPIv3Key == "" && !c.WeChatPayMock:
		return errors.New("WECHAT_PAY_API_V3_KEY is required when WECHAT_PAY_MCH_ID is set and WECHAT_PAY_MOCK is not enabled")
	case !c.WeChatPayMock &&
		((c.WeChatPayMchID != "" || c.WeChatAPIv3Key != "" ||
			c.WeChatPayAppID != "" || c.WeChatPayMchPrivateKeyPath != "" ||
			c.WeChatPayMchCertPath != "" || c.WeChatPayNotifyURL != "") &&
			(c.WeChatPayMchID == "" || c.WeChatAPIv3Key == "" ||
				c.WeChatPayAppID == "" || c.WeChatPayMchPrivateKeyPath == "" ||
				c.WeChatPayMchCertPath == "" || c.WeChatPayNotifyURL == "")):
		return errors.New("real WeChat Pay mode requires ALL of: WECHAT_PAY_MCH_ID, WECHAT_PAY_API_V3_KEY, WECHAT_PAY_APP_ID, " +
			"WECHAT_PAY_MCH_PRIVATE_KEY_PATH, WECHAT_PAY_MCH_CERT_PATH, WECHAT_PAY_NOTIFY_URL")
	}
	// Test/mock escape hatches each bypass a real security boundary
	// (/test/login mints arbitrary JWTs, WECHAT_PAY_MOCK accepts unsigned
	// payment webhooks, WECHAT_OAUTH_MOCK logs in a fixed identity). They
	// exist for dev/e2e only — hard-fail at startup when one combines with
	// a production signal so a stray env line in a production .env is
	// caught at deploy time instead of silently opening the bypass.
	//
	// The primary production signal is APP_ENV, NOT PAYPAL_ENV: cn-prod is
	// a WeChat-Pay deployment that never sets PAYPAL_ENV, so a PayPal-keyed
	// guard never fires there (audit C-1). Load() defaults APP_ENV to
	// "prod", so an unset variable is production — fail closed.
	if IsProductionEnv(c.AppEnv) {
		if c.PaypalL3E2EMode {
			return errors.New("PAYPAL_L3_E2E_MODE must not be enabled when APP_ENV is production (set APP_ENV to a non-production value like dev/staging to use mock switches)")
		}
		if c.WeChatPayMock {
			return errors.New("WECHAT_PAY_MOCK must not be enabled when APP_ENV is production (set APP_ENV to a non-production value like dev/staging to use mock switches)")
		}
		if c.WeChatOAuthMock {
			return errors.New("WECHAT_OAUTH_MOCK must not be enabled when APP_ENV is production (set APP_ENV to a non-production value like dev/staging to use mock switches)")
		}
		// 2026-10 安全审计：DATABASE_URL 的代码默认值带 sslmode=disable，
		// 对流量离开本机的数据库意味着凭据与查询（含 PII、支付流水）明文
		// 过网。loopback 与 docker/compose 单机内网（单标签服务名）豁免—
		// 同机明文无可嗅探面；私有网段 IP 与多标签域名仍强制 TLS。
		if dbURLDisablesTLSForRemoteHost(c.DatabaseURL) {
			return errors.New("DATABASE_URL must not use sslmode=disable for a non-loopback database when APP_ENV is production (use sslmode=require or higher)")
		}
	}
	// Keep the PayPal-specific semantics: the live PayPal channel is an
	// independent production signal that must also refuse every mock
	// switch, regardless of APP_ENV.
	if c.PaypalEnv == "live" {
		if c.PaypalL3E2EMode {
			return errors.New("PAYPAL_L3_E2E_MODE must not be enabled when PAYPAL_ENV=live")
		}
		if c.WeChatPayMock {
			return errors.New("WECHAT_PAY_MOCK must not be enabled when PAYPAL_ENV=live")
		}
		if c.WeChatOAuthMock {
			return errors.New("WECHAT_OAUTH_MOCK must not be enabled when PAYPAL_ENV=live")
		}
	}
	// PADDLE_ENV=live is the same class of independent production signal as
	// PAYPAL_ENV=live: a deployment wired to the live Paddle channel must
	// refuse every mock switch even when APP_ENV is misconfigured to a
	// non-production value — otherwise WECHAT_PAY_MOCK would start on a
	// live-billing host and accept unsigned payment webhooks.
	if c.PaddleEnv == "live" {
		if c.PaypalL3E2EMode {
			return errors.New("PAYPAL_L3_E2E_MODE must not be enabled when PADDLE_ENV=live")
		}
		if c.WeChatPayMock {
			return errors.New("WECHAT_PAY_MOCK must not be enabled when PADDLE_ENV=live")
		}
		if c.WeChatOAuthMock {
			return errors.New("WECHAT_OAUTH_MOCK must not be enabled when PADDLE_ENV=live")
		}
	}
	// A fully-populated real WeChat Pay credential tuple alongside a mock
	// switch is the same class of misconfig: the deployment looks production
	// but the bypass is armed. WECHAT_PAY_MOCK disarms the webhook verifier;
	// WECHAT_OAUTH_MOCK logs in a fixed identity — neither is tolerable on
	// a host wired to real WeChat merchant credentials.
	if c.hasFullRealWeChatPayCredentials() {
		if c.WeChatPayMock {
			return errors.New("WECHAT_PAY_MOCK must not be enabled when real WeChat Pay credentials are fully configured")
		}
		if c.WeChatOAuthMock {
			return errors.New("WECHAT_OAUTH_MOCK must not be enabled when real WeChat Pay credentials are fully configured")
		}
	}
	// /test/login mints arbitrary JWTs; arming it on a host that holds real
	// PayPal client credentials (matching whatever PAYPAL_ENV selects) is
	// the PayPal-side analog of the WeChat guard above.
	if c.PaypalL3E2EMode && c.PaypalClientID != "" && c.PaypalClientSecret != "" {
		return errors.New("PAYPAL_L3_E2E_MODE must not be enabled when real PayPal client credentials (PAYPAL_CLIENT_ID/PAYPAL_CLIENT_SECRET) are configured")
	}
	// Paddle Billing:PaddleEnv 为空 = 渠道未启用,全部校验跳过。
	switch c.PaddleEnv {
	case "", "sandbox", "live":
	default:
		return fmt.Errorf("PADDLE_ENV must be empty, sandbox, or live, got %q", c.PaddleEnv)
	}
	// Half-configured deployments must fail fast at boot, not at runtime:
	// main.go wires the webhook verifier on the secret alone, so a
	// secret-without-env deployment would accept webhooks while refusing
	// orders and 500ing every renewal (paddle client never wired) — an
	// infinite Paddle retry loop with no startup signal.
	if c.PaddleEnv == "" && !c.PaddleMock {
		if c.PaddleAPIKey != "" || c.PaddleWebhookSecret != "" || c.PaddleClientToken != "" {
			return errors.New("PADDLE_ENV is required when PADDLE_API_KEY / PADDLE_WEBHOOK_SECRET / PADDLE_CLIENT_TOKEN is set (or enable PADDLE_MOCK for dev/e2e)")
		}
	}
	if c.PaddleMock {
		if IsProductionEnv(c.AppEnv) {
			return errors.New("PADDLE_MOCK must not be enabled when APP_ENV is production (set APP_ENV to a non-production value like dev/staging to use mock switches)")
		}
		if c.PaddleEnv == "live" {
			return errors.New("PADDLE_MOCK must not be enabled when PADDLE_ENV=live")
		}
		if c.PaddleAPIKey != "" {
			return errors.New("PADDLE_MOCK must not be enabled when real PADDLE_API_KEY is configured")
		}
	}
	if c.PaddleEnv != "" && !c.PaddleMock {
		if c.PaddleAPIKey == "" {
			return errors.New("PADDLE_API_KEY is required when PADDLE_ENV is set (or enable PADDLE_MOCK for dev/e2e)")
		}
		if c.PaddleWebhookSecret == "" {
			return errors.New("PADDLE_WEBHOOK_SECRET is required when PADDLE_ENV is set")
		}
		if c.PaddlePricesJSON == "" {
			return errors.New("PADDLE_PRICES_JSON is required when PADDLE_ENV is set (plan_id → price_id map)")
		}
	}
	if c.PaddlePricesJSON != "" {
		m := map[string]string{}
		if err := json.Unmarshal([]byte(c.PaddlePricesJSON), &m); err != nil {
			return fmt.Errorf("PADDLE_PRICES_JSON must be a JSON object of plan_id → price_id: %v", err)
		}
		for planID, priceID := range m {
			if planID == "" || !strings.HasPrefix(priceID, "pri_") {
				return fmt.Errorf("PADDLE_PRICES_JSON entry %q must map to a price_id (pri_...), got %q", planID, priceID)
			}
		}
		if c.PaddleEnv != "" && !c.PaddleMock && len(m) == 0 {
			return errors.New("PADDLE_PRICES_JSON must not be empty when PADDLE_ENV is set")
		}
		c.PaddlePrices = m
	}
	if c.PaddleLegacyPricePlansJSON != "" {
		var legacy map[string]string
		if err := json.Unmarshal([]byte(c.PaddleLegacyPricePlansJSON), &legacy); err != nil {
			return fmt.Errorf("PADDLE_LEGACY_PRICE_PLANS_JSON must be a JSON object of price_id → plan_id: %w", err)
		}
		for priceID, planID := range legacy {
			if !strings.HasPrefix(priceID, "pri_") || c.PaddlePrices[planID] == "" {
				return errors.New("PADDLE_LEGACY_PRICE_PLANS_JSON must map Paddle price IDs to configured plans")
			}
		}
		for planID, priceID := range c.PaddlePrices {
			if legacyPlan := legacy[priceID]; legacyPlan != "" && legacyPlan != planID {
				return errors.New("PADDLE_LEGACY_PRICE_PLANS_JSON cannot assign a current Paddle price to a different plan")
			}
		}
		c.PaddleLegacyPricePlans = legacy
	}
	// APIv3Key is 32 bytes exactly — used both as the HMAC key for
	// inbound signature verification and as the AES-GCM key for resource
	// decryption. Wrong-sized values would silently misalign AES block
	// boundaries at request time; catch them at startup.
	if !c.WeChatPayMock && c.WeChatAPIv3Key != "" && len(c.WeChatAPIv3Key) != 32 {
		return errors.New("WECHAT_PAY_API_V3_KEY must be exactly 32 bytes")
	}
	// Chat (DeepSeek proxy) is optional: empty key = endpoint disabled.
	// When the key is set, the base URL and model must be sane — an empty
	// model would be rejected upstream with a confusing 400 instead of a
	// clear startup error.
	if c.DeepSeekAPIKey != "" && c.DeepSeekBaseURL == "" {
		return errors.New("DEEPSEEK_BASE_URL is required when DEEPSEEK_API_KEY is set")
	}
	if c.DeepSeekAPIKey != "" && c.DeepSeekModel == "" {
		return errors.New("DEEPSEEK_MODEL is required when DEEPSEEK_API_KEY is set")
	}
	// A malformed base URL (e.g. missing scheme, or a non-HTTP scheme like
	// ftp://) only surfaces at request time as a permanent 502 — catch it
	// at startup instead.
	if c.DeepSeekAPIKey != "" {
		u, err := url.Parse(c.DeepSeekBaseURL)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return errors.New("DEEPSEEK_BASE_URL must be an absolute http(s) URL (e.g. https://api.deepseek.com)")
		}
	}
	// Inference credential vault keys: when present they must parse (the
	// vault itself fails closed at request time when unset). Rejecting bad
	// material at startup beats discovering a hex typo the first time an
	// operator tries to store a credential.
	if c.InferenceCredentialKeys != "" {
		if _, _, err := credentials.ParseKeysEnv(c.InferenceCredentialKeys); err != nil {
			return fmt.Errorf("INFERENCE_CREDENTIAL_KEYS: %v", err)
		}
	}
	// /chat 网关迁移开关：开启时必须配置默认模型（旧无 model 默认的承接
	// 者），否则 facade 无模型可路由。
	if c.InferenceKayaChatGateway && c.KayaChatModel == "" {
		return errors.New("KAYA_CHAT_MODEL is required when INFERENCE_KAYA_CHAT_GATEWAY=1")
	}
	// Recovery grace floor (Task 9 审查修复): the sweep grace must exceed
	// the worst LIVE phase of one request — deployment RequestTimeout
	// (default 10min) covers dispatch, nginx lets /v1/chat/completions SSE
	// run 700s, settlement adds 15s. A shorter grace sweeps live long
	// requests and settles them at the full hold while still streaming.
	// 联动校验（对抗评审 C1 已落地）：deployment 写路径强制
	// RequestTimeout < 生效 grace —— catalog.SetRecoveryGrace 在启动时以本
	// 值布线，catalog.ValidateDeploymentRecoveryWindow 在 operator CRUD /
	// 批量导入 / env 导入三处收口执行比较。
	if c.InferenceRecoveryGrace < 12*time.Minute {
		return fmt.Errorf("INFERENCE_RECOVERY_GRACE=%s is below the 12m floor (must exceed worst live request phase: 700s SSE relay + 15s settlement)", c.InferenceRecoveryGrace)
	}
	// Task 12: OAuth connector registry must parse when present (each spec
	// validated: endpoints absolute URLs, client_id/redirect_url required,
	// keys unique). A typo discovered at startup beats a 500 at the first
	// authorization attempt.
	if c.InferenceOAuthConnectorsJSON != "" {
		if _, err := connector.ParseRegistry(c.InferenceOAuthConnectorsJSON); err != nil {
			return fmt.Errorf("INFERENCE_OAUTH_CONNECTORS_JSON: %v", err)
		}
	}
	// Multi-model catalog: malformed JSON or a broken reference must kill
	// the process at boot, not surface as per-request 502s.
	if c.LLMProvidersJSON != "" {
		if _, err := llm.ParseCatalog(c.LLMProvidersJSON); err != nil {
			return err
		}
	}
	return nil
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// splitCSV 解析逗号分隔 env;空串返回 nil;每项 TrimSpace 后丢弃空项。
func splitCSV(s string) []string {
	if s == "" {
		return nil
	}
	var out []string
	for _, part := range strings.Split(s, ",") {
		if p := strings.TrimSpace(part); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func parseDurationOr(s string, fallback time.Duration) time.Duration {
	d, err := time.ParseDuration(s)
	if err != nil {
		// Log loudly so operators see typos (e.g. JWT_ACCESS_TTL=15
		// without a unit) at startup instead of finding out in
		// production when a token TTL is wildly wrong.
		log.Printf("config: parse duration %q failed (%v); using fallback %s", s, err, fallback)
		return fallback
	}
	return d
}

func parseIntOr(s string, fallback int) int {
	n, err := strconv.Atoi(strings.TrimSpace(s))
	if err != nil || n < 0 {
		log.Printf("config: parse int %q failed; using fallback %d", s, fallback)
		return fallback
	}
	return n
}
