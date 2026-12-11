package config

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestLoad_Defaults(t *testing.T) {
	// Clear all relevant env vars so defaults are used.
	envVars := []string{
		"PORT", "DATABASE_URL", "RSA_PRIVATE_KEY_PATH", "RSA_PUBLIC_KEY_PATH",
		"JWT_ACCESS_TTL", "JWT_REFRESH_TTL",
		"GITHUB_CLIENT_ID", "GITHUB_CLIENT_SECRET",
	}
	for _, k := range envVars {
		orig, had := os.LookupEnv(k)
		os.Unsetenv(k)
		t.Cleanup(func() {
			if had {
				os.Setenv(k, orig)
			} else {
				os.Unsetenv(k)
			}
		})
	}

	cfg := Load()

	if cfg.Port != "8080" {
		t.Errorf("Port: got %q, want %q", cfg.Port, "8080")
	}
	if cfg.DatabaseURL != "postgres://localhost/yunhou_users?sslmode=disable" {
		t.Errorf("DatabaseURL: got %q, want %q", cfg.DatabaseURL, "postgres://localhost/yunhou_users?sslmode=disable")
	}
	if cfg.RSAPrivate != "keys/private.pem" {
		t.Errorf("RSAPrivate: got %q, want %q", cfg.RSAPrivate, "keys/private.pem")
	}
	if cfg.RSAPublic != "keys/public.pem" {
		t.Errorf("RSAPublic: got %q, want %q", cfg.RSAPublic, "keys/public.pem")
	}
	if cfg.JWTAccessTTL != 15*time.Minute {
		t.Errorf("JWTAccessTTL: got %v, want %v", cfg.JWTAccessTTL, 15*time.Minute)
	}
	if cfg.JWTRefreshTTL != 168*time.Hour {
		t.Errorf("JWTRefreshTTL: got %v, want %v", cfg.JWTRefreshTTL, 168*time.Hour)
	}
	// OAuth fields should be empty when env vars are unset
	if cfg.GitHubClientID != "" {
		t.Errorf("GitHubClientID: got %q, want empty", cfg.GitHubClientID)
	}
	if cfg.GitHubClientSecret != "" {
		t.Errorf("GitHubClientSecret: got %q, want empty", cfg.GitHubClientSecret)
	}
}

func TestLoad_EnvVarsOverride(t *testing.T) {
	envVars := map[string]string{
		"PORT":                 "3000",
		"DATABASE_URL":         "postgres://user:pass@host/db",
		"RSA_PRIVATE_KEY_PATH": "/tmp/priv.pem",
		"RSA_PUBLIC_KEY_PATH":  "/tmp/pub.pem",
		"JWT_ACCESS_TTL":       "30m",
		"JWT_REFRESH_TTL":      "72h",
		"GITHUB_CLIENT_ID":     "gh-id",
		"GITHUB_CLIENT_SECRET": "gh-secret",
	}

	for k, v := range envVars {
		orig, had := os.LookupEnv(k)
		os.Setenv(k, v)
		t.Cleanup(func() {
			if had {
				os.Setenv(k, orig)
			} else {
				os.Unsetenv(k)
			}
		})
	}

	cfg := Load()

	if cfg.Port != "3000" {
		t.Errorf("Port: got %q, want %q", cfg.Port, "3000")
	}
	if cfg.DatabaseURL != "postgres://user:pass@host/db" {
		t.Errorf("DatabaseURL: got %q, want %q", cfg.DatabaseURL, "postgres://user:pass@host/db")
	}
	if cfg.RSAPrivate != "/tmp/priv.pem" {
		t.Errorf("RSAPrivate: got %q, want %q", cfg.RSAPrivate, "/tmp/priv.pem")
	}
	if cfg.RSAPublic != "/tmp/pub.pem" {
		t.Errorf("RSAPublic: got %q, want %q", cfg.RSAPublic, "/tmp/pub.pem")
	}
	if cfg.JWTAccessTTL != 30*time.Minute {
		t.Errorf("JWTAccessTTL: got %v, want %v", cfg.JWTAccessTTL, 30*time.Minute)
	}
	if cfg.JWTRefreshTTL != 72*time.Hour {
		t.Errorf("JWTRefreshTTL: got %v, want %v", cfg.JWTRefreshTTL, 72*time.Hour)
	}
	if cfg.GitHubClientID != "gh-id" {
		t.Errorf("GitHubClientID: got %q, want %q", cfg.GitHubClientID, "gh-id")
	}
	if cfg.GitHubClientSecret != "gh-secret" {
		t.Errorf("GitHubClientSecret: got %q, want %q", cfg.GitHubClientSecret, "gh-secret")
	}
}

func TestEnvOr(t *testing.T) {
	t.Parallel()

	t.Run("returns env value when set", func(t *testing.T) {
		t.Parallel()
		key := "TEST_ENVOR_SET"
		os.Setenv(key, "from-env")
		defer os.Unsetenv(key)
		if got := envOr(key, "fallback"); got != "from-env" {
			t.Errorf("envOr: got %q, want %q", got, "from-env")
		}
	})

	t.Run("returns fallback when env is empty", func(t *testing.T) {
		t.Parallel()
		key := "TEST_ENVOR_EMPTY"
		os.Unsetenv(key)
		if got := envOr(key, "fallback"); got != "fallback" {
			t.Errorf("envOr: got %q, want %q", got, "fallback")
		}
	})

	t.Run("returns fallback when env is not set", func(t *testing.T) {
		t.Parallel()
		key := "TEST_ENVOR_UNSET"
		os.Unsetenv(key)
		if got := envOr(key, "default"); got != "default" {
			t.Errorf("envOr: got %q, want %q", got, "default")
		}
	})

	t.Run("returns env value even if fallback is empty", func(t *testing.T) {
		t.Parallel()
		key := "TEST_ENVOR_SET_EMPTY_FB"
		os.Setenv(key, "has-value")
		defer os.Unsetenv(key)
		if got := envOr(key, ""); got != "has-value" {
			t.Errorf("envOr: got %q, want %q", got, "has-value")
		}
	})
}

// TestValidate_HappyPath confirms a fully-populated Config passes validation.
func TestValidate_HappyPath(t *testing.T) {
	t.Parallel()
	cfg := &Config{
		DatabaseURL:                "postgres://x",
		RSAPrivate:                 "priv",
		RSAPublic:                  "pub",
		JWTAccessTTL:               15 * time.Minute,
		JWTRefreshTTL:              168 * time.Hour,
		OrderExpiryDuration:        30 * time.Minute,
		SweeperInterval:            1 * time.Minute,
		UsageTokenBucketSize:       "hour",
		UsageTokenRetentionDays:    180,
		UsageTokenExportMaxRows:    500000,
		OAuthStateSecret:           "test-state-secret-thirty-two-bytes-min-len",
		WeChatAPIv3Key:             "0123456789abcdef0123456789abcdef", // 32 bytes
		WeChatPayMchID:             "1900000001",
		WeChatPayAppID:             "wx1900000109",
		WeChatPayMchPrivateKeyPath: "/etc/wechat/apiclient_key.pem",
		WeChatPayMchCertPath:       "/etc/wechat/apiclient_cert.pem",
		WeChatPayNotifyURL:         "https://example.com/webhooks/payment/wechat_pay",
		InferenceRecoveryGrace:     15 * time.Minute,
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("want nil, got %v", err)
	}
}

// TestValidate_RelayTicketSecretStrength guards the HMAC ticket secret floor:
// empty = relay disabled (valid); once set, <32 chars is rejected (forgeable
// by brute force), ≥32 passes — the same floor as OAUTH_STATE_SECRET.
func TestValidate_RelayTicketSecretStrength(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name    string
		secret  string
		wantErr bool
	}{
		{"empty disables relay", "", false},
		{"32 chars ok", strings.Repeat("a", 32), false},
		{"64 chars ok", strings.Repeat("a", 64), false},
		{"31 chars rejected", strings.Repeat("a", 31), true},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := validRealWeChatConfig()
			cfg.RelayTicketSecret = tc.secret
			err := cfg.Validate()
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for %d-char secret, got nil", len(tc.secret))
				}
				if !strings.Contains(err.Error(), "RELAY_TICKET_SECRET") {
					t.Errorf("error message missing RELAY_TICKET_SECRET: %v", err)
				}
			} else if err != nil {
				t.Fatalf("want nil for %d-char secret, got %v", len(tc.secret), err)
			}
		})
	}
}

// TestValidate_RelayTicketSecretPreviousStrength pins the same 32-char floor
// for the rotation-window previous secret: while set it is trusted for
// ticket verification exactly like the primary, so a weak previous secret is
// just as forgeable.
func TestValidate_RelayTicketSecretPreviousStrength(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name    string
		secret  string
		wantErr bool
	}{
		{"empty (no rotation) ok", "", false},
		{"32 chars ok", strings.Repeat("b", 32), false},
		{"31 chars rejected", strings.Repeat("b", 31), true},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := validRealWeChatConfig()
			cfg.RelayTicketSecretPrev = tc.secret
			err := cfg.Validate()
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for %d-char previous secret, got nil", len(tc.secret))
				}
				if !strings.Contains(err.Error(), "RELAY_TICKET_SECRET_PREVIOUS") {
					t.Errorf("error message missing RELAY_TICKET_SECRET_PREVIOUS: %v", err)
				}
			} else if err != nil {
				t.Fatalf("want nil for %d-char previous secret, got %v", len(tc.secret), err)
			}
		})
	}
}

// TestValidate_RelayWSURLScheme pins the optional ws_url override: empty =
// derive from request Host (valid); ws:// and wss:// accepted; anything else
// (https://, bare host, garbage) is rejected — a typo'd override would
// silently hand clients an unconnectable URL.
func TestValidate_RelayWSURLScheme(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name    string
		wsURL   string
		wantErr bool
	}{
		{"empty derives from Host", "", false},
		{"wss ok", "wss://api.example.com/relay/ws", false},
		{"ws ok", "ws://localhost:8080/relay/ws", false},
		{"https rejected", "https://api.example.com/relay/ws", true},
		{"bare host rejected", "api.example.com/relay/ws", true},
		{"garbage rejected", "not-a-url", true},
		{"hostless rejected", "wss://", true},
		{"path-only rejected", "wss:///relay/ws", true},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := validRealWeChatConfig()
			cfg.RelayWSURL = tc.wsURL
			err := cfg.Validate()
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for %q, got nil", tc.wsURL)
				}
				if !strings.Contains(err.Error(), "RELAY_WS_URL") {
					t.Errorf("error message missing RELAY_WS_URL: %v", err)
				}
			} else if err != nil {
				t.Fatalf("want nil for %q, got %v", tc.wsURL, err)
			}
		})
	}
}

func TestValidate_ErrorPaths(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name      string
		mutate    func(c *Config)
		needleSub string // substring the error message should contain
	}{
		{"missing database_url",
			func(c *Config) { c.DatabaseURL = "" },
			"DATABASE_URL",
		},
		{"missing rsa_private",
			func(c *Config) { c.RSAPrivate = "" },
			"RSA_PRIVATE_KEY_PATH",
		},
		{"missing rsa_public",
			func(c *Config) { c.RSAPublic = "" },
			"RSA_PUBLIC_KEY_PATH",
		},
		{"zero jwt_access_ttl",
			func(c *Config) { c.JWTAccessTTL = 0 },
			"JWT_ACCESS_TTL",
		},
		{"refresh_ttl <= access_ttl",
			func(c *Config) {
				c.JWTAccessTTL = 10 * time.Minute
				c.JWTRefreshTTL = 10 * time.Minute
			},
			"JWT_REFRESH_TTL must be strictly greater",
		},
		{"refresh_ttl > 365 days",
			func(c *Config) {
				c.JWTAccessTTL = 24 * time.Hour
				c.JWTRefreshTTL = 400 * 24 * time.Hour
			},
			"JWT_REFRESH_TTL must be at most 365 days",
		},
		{"zero order_expiry",
			func(c *Config) { c.OrderExpiryDuration = 0 },
			"ORDER_EXPIRY_DURATION",
		},
		{"zero sweeper_interval",
			func(c *Config) { c.SweeperInterval = 0 },
			"SWEEPER_INTERVAL",
		},
		{"sweeper_interval >= order_expiry",
			func(c *Config) {
				c.OrderExpiryDuration = 5 * time.Minute
				c.SweeperInterval = 5 * time.Minute
			},
			"SWEEPER_INTERVAL must be strictly less",
		},
		{"missing oauth_state_secret",
			func(c *Config) { c.OAuthStateSecret = "" },
			"OAUTH_STATE_SECRET",
		},
		{"oauth_state_secret too short",
			func(c *Config) { c.OAuthStateSecret = "short" },
			"OAUTH_STATE_SECRET",
		},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := &Config{
				DatabaseURL:             "postgres://x",
				RSAPrivate:              "priv",
				RSAPublic:               "pub",
				JWTAccessTTL:            15 * time.Minute,
				JWTRefreshTTL:           168 * time.Hour,
				OrderExpiryDuration:     30 * time.Minute,
				SweeperInterval:         1 * time.Minute,
				UsageTokenBucketSize:    "hour",
				UsageTokenRetentionDays: 180,
				UsageTokenExportMaxRows: 500000,
				OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
				InferenceRecoveryGrace:  15 * time.Minute,
				WeChatAPIv3Key:          "0123456789abcdef0123456789abcdef",
				WeChatPayMchID:          "1900000001",
			}
			tc.mutate(cfg)
			err := cfg.Validate()
			if err == nil {
				t.Fatalf("want error, got nil")
			}
			if !strings.Contains(err.Error(), tc.needleSub) {
				t.Errorf("error message missing %q: %v", tc.needleSub, err)
			}
		})
	}
}

// TestValidate_RecoveryGraceFloor pins the Task 9 grace floor: the recovery
// sweep grace must exceed the worst live request phase (deployment
// RequestTimeout default 10m, nginx SSE relay 700s, settlement 15s) — a
// shorter grace settles LIVE long requests at their full hold.
func TestValidate_RecoveryGraceFloor(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			DatabaseURL:             "postgres://x",
			RSAPrivate:              "priv",
			RSAPublic:               "pub",
			JWTAccessTTL:            15 * time.Minute,
			JWTRefreshTTL:           168 * time.Hour,
			OrderExpiryDuration:     30 * time.Minute,
			SweeperInterval:         1 * time.Minute,
			UsageTokenBucketSize:    "hour",
			UsageTokenRetentionDays: 180,
			UsageTokenExportMaxRows: 500000,
			OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
		}
	}
	cfg := base()
	cfg.InferenceRecoveryGrace = 5 * time.Minute
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "INFERENCE_RECOVERY_GRACE") {
		t.Errorf("grace below floor must fail, got %v", err)
	}
	cfg = base()
	cfg.InferenceRecoveryGrace = 15 * time.Minute
	if err := cfg.Validate(); err != nil {
		t.Errorf("grace at default must pass, got %v", err)
	}
}

// TestValidate_DeepSeek walks the chat-proxy validation branches: config is
// only checked when DEEPSEEK_API_KEY is set (empty key = endpoint disabled,
// base URL/model are then irrelevant), and the base URL must be an absolute
// http(s) URL so a typo can't turn every /chat call into a permanent 502.
func TestValidate_DeepSeek(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			DatabaseURL:                "postgres://x",
			RSAPrivate:                 "priv",
			RSAPublic:                  "pub",
			JWTAccessTTL:               15 * time.Minute,
			JWTRefreshTTL:              168 * time.Hour,
			OrderExpiryDuration:        30 * time.Minute,
			SweeperInterval:            1 * time.Minute,
			UsageTokenBucketSize:       "hour",
			UsageTokenRetentionDays:    180,
			UsageTokenExportMaxRows:    500000,
			OAuthStateSecret:           "test-state-secret-thirty-two-bytes-min-len",
			WeChatAPIv3Key:             "0123456789abcdef0123456789abcdef",
			WeChatPayMchID:             "1900000001",
			WeChatPayAppID:             "wx1900000109",
			WeChatPayMchPrivateKeyPath: "/etc/wechat/apiclient_key.pem",
			WeChatPayMchCertPath:       "/etc/wechat/apiclient_cert.pem",
			WeChatPayNotifyURL:         "https://example.com/webhooks/payment/wechat_pay",
			DeepSeekAPIKey:             "sk-test",
			DeepSeekBaseURL:            "https://api.deepseek.com",
			DeepSeekModel:              "deepseek-v4-flash",
			InferenceRecoveryGrace:     15 * time.Minute,
		}
	}

	// Happy path: key + sane URL + model validates.
	if err := base().Validate(); err != nil {
		t.Fatalf("happy path: want nil, got %v", err)
	}
	// Disabled chat: garbage base URL is irrelevant when the key is empty.
	disabled := base()
	disabled.DeepSeekAPIKey = ""
	disabled.DeepSeekBaseURL = "not a url"
	disabled.DeepSeekModel = ""
	if err := disabled.Validate(); err != nil {
		t.Fatalf("disabled chat: want nil, got %v", err)
	}

	cases := []struct {
		name      string
		mutate    func(c *Config)
		needleSub string
	}{
		{"empty base url", func(c *Config) { c.DeepSeekBaseURL = "" }, "DEEPSEEK_BASE_URL is required"},
		{"empty model", func(c *Config) { c.DeepSeekModel = "" }, "DEEPSEEK_MODEL is required"},
		{"missing scheme", func(c *Config) { c.DeepSeekBaseURL = "api.deepseek.com" }, "absolute http(s) URL"},
		{"non-http scheme", func(c *Config) { c.DeepSeekBaseURL = "ftp://api.deepseek.com" }, "absolute http(s) URL"},
		{"missing host", func(c *Config) { c.DeepSeekBaseURL = "https://" }, "absolute http(s) URL"},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := base()
			tc.mutate(cfg)
			err := cfg.Validate()
			if err == nil {
				t.Fatal("want error, got nil")
			}
			if !strings.Contains(err.Error(), tc.needleSub) {
				t.Errorf("error message missing %q: %v", tc.needleSub, err)
			}
		})
	}
}

// TestLoad_PaymentChannelDefaults confirms that when the payment-channel
// env vars are unset, the corresponding Config fields are empty (the docs
// promise "Empty = <channel> webhooks return 404") and ORDER_EXPIRY_*
// fall back to the documented defaults. Without this, a typo in
// config.go:77-80 would silently drop every channel secret and turn all
// four webhook endpoints into 404s at runtime — no Validate() catches it
// because the fields are allowed to be empty.
func TestLoad_PaymentChannelDefaults(t *testing.T) {
	for _, k := range []string{
		"STRIPE_WEBHOOK_SECRET", "WECHAT_PAY_API_V3_KEY",
		"ALIPAY_PUBLIC_KEY_PATH",
		"ORDER_EXPIRY_DURATION", "SWEEPER_INTERVAL",
	} {
		orig, had := os.LookupEnv(k)
		os.Unsetenv(k)
		if had {
			t.Cleanup(func() { os.Setenv(k, orig) })
		} else {
			t.Cleanup(func() { os.Unsetenv(k) })
		}
	}

	cfg := Load()
	if cfg.StripeWebhookSecret != "" {
		t.Errorf("StripeWebhookSecret default: got %q, want empty", cfg.StripeWebhookSecret)
	}
	if cfg.WeChatAPIv3Key != "" {
		t.Errorf("WeChatAPIv3Key default: got %q, want empty", cfg.WeChatAPIv3Key)
	}
	if cfg.AlipayPublicKeyPath != "" {
		t.Errorf("AlipayPublicKeyPath default: got %q, want empty", cfg.AlipayPublicKeyPath)
	}
	if cfg.OrderExpiryDuration != 30*time.Minute {
		t.Errorf("OrderExpiryDuration default: got %v, want 30m", cfg.OrderExpiryDuration)
	}
	if cfg.SweeperInterval != 1*time.Minute {
		t.Errorf("SweeperInterval default: got %v, want 1m", cfg.SweeperInterval)
	}
}

// TestLoad_PaymentChannelOverrides confirms the same six env vars override
// the defaults when set. Pairs with TestLoad_PaymentChannelDefaults — the
// two together cover the Load() path for every payment-channel field.
func TestLoad_PaymentChannelOverrides(t *testing.T) {
	envVars := map[string]string{
		"STRIPE_WEBHOOK_SECRET":  "whsec_x",
		"WECHAT_PAY_API_V3_KEY":  "12345678901234567890123456789012", // 32 bytes
		"ALIPAY_PUBLIC_KEY_PATH": "/etc/alipay.pem",
		"ORDER_EXPIRY_DURATION":  "5m",
		"SWEEPER_INTERVAL":       "30s",
	}
	for k, v := range envVars {
		orig, had := os.LookupEnv(k)
		os.Setenv(k, v)
		if had {
			t.Cleanup(func() { os.Setenv(k, orig) })
		} else {
			t.Cleanup(func() { os.Unsetenv(k) })
		}
	}

	cfg := Load()
	if cfg.StripeWebhookSecret != "whsec_x" {
		t.Errorf("StripeWebhookSecret override: got %q", cfg.StripeWebhookSecret)
	}
	if cfg.WeChatAPIv3Key != "12345678901234567890123456789012" {
		t.Errorf("WeChatAPIv3Key override: got %q", cfg.WeChatAPIv3Key)
	}
	if cfg.AlipayPublicKeyPath != "/etc/alipay.pem" {
		t.Errorf("AlipayPublicKeyPath override: got %q", cfg.AlipayPublicKeyPath)
	}
	if cfg.OrderExpiryDuration != 5*time.Minute {
		t.Errorf("OrderExpiryDuration override: got %v, want 5m", cfg.OrderExpiryDuration)
	}
	if cfg.SweeperInterval != 30*time.Second {
		t.Errorf("SweeperInterval override: got %v, want 30s", cfg.SweeperInterval)
	}
}

// TestLoad_PaypalDefaults verifies the new PAYPAL_* defaults.
func TestLoad_PaypalDefaults(t *testing.T) {
	for _, k := range []string{
		"PAYPAL_ENV", "PAYPAL_WEBHOOK_ID_SANDBOX", "PAYPAL_WEBHOOK_ID_LIVE",
		"PAYPAL_API_BASE_SANDBOX", "PAYPAL_API_BASE_LIVE",
	} {
		orig, had := os.LookupEnv(k)
		os.Unsetenv(k)
		if had {
			t.Cleanup(func() { os.Setenv(k, orig) })
		} else {
			t.Cleanup(func() { os.Unsetenv(k) })
		}
	}

	cfg := Load()
	if cfg.PaypalEnv != "" {
		t.Errorf("PaypalEnv default: got %q, want empty (must be set explicitly; avoids accidental live)", cfg.PaypalEnv)
	}
	if cfg.PaypalAPIBaseSandbox != "https://api-m.sandbox.paypal.com" {
		t.Errorf("PaypalAPIBaseSandbox default: got %q", cfg.PaypalAPIBaseSandbox)
	}
	if cfg.PaypalAPIBaseLive != "https://api-m.paypal.com" {
		t.Errorf("PaypalAPIBaseLive default: got %q", cfg.PaypalAPIBaseLive)
	}
	if cfg.PaypalWebhookIDSandbox != "" || cfg.PaypalWebhookIDLive != "" {
		t.Errorf("webhook IDs should default to empty, got %q / %q",
			cfg.PaypalWebhookIDSandbox, cfg.PaypalWebhookIDLive)
	}
}

// TestLoad_PaypalEnvOverride confirms PAYPAL_ENV=sandbox flows through Load.
func TestLoad_PaypalEnvOverride(t *testing.T) {
	os.Setenv("PAYPAL_ENV", "sandbox")
	defer os.Unsetenv("PAYPAL_ENV")
	cfg := Load()
	if cfg.PaypalEnv != "sandbox" {
		t.Errorf("PaypalEnv override: got %q, want sandbox", cfg.PaypalEnv)
	}
}

// TestLoad_WeChatOAuthMock covers the WECHAT_OAUTH_MOCK toggle:
//
//	"1" → true (handler short-circuits); any other value or unset → false
//
// (production behaviour). The boolean must NOT be a string-true; an
// operator setting "true" by accident should NOT enable mock mode.
func TestLoad_WeChatOAuthMock(t *testing.T) {
	cases := []struct {
		name, set, want string
	}{
		{"unset → false", "", "false"},
		{"=1 → true", "1", "true"},
		{"=0 → false", "0", "false"},
		{"=true (literal) → false", "true", "false"},
		{"=yes → false", "yes", "false"},
		{"=random → false", "xxx", "false"},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			orig, had := os.LookupEnv("WECHAT_OAUTH_MOCK")
			if tc.set != "" {
				os.Setenv("WECHAT_OAUTH_MOCK", tc.set)
			} else {
				os.Unsetenv("WECHAT_OAUTH_MOCK")
			}
			t.Cleanup(func() {
				if had {
					os.Setenv("WECHAT_OAUTH_MOCK", orig)
				} else {
					os.Unsetenv("WECHAT_OAUTH_MOCK")
				}
			})
			cfg := Load()
			got := "false"
			if cfg.WeChatOAuthMock {
				got = "true"
			}
			if got != tc.want {
				t.Errorf("WeChatOAuthMock with %q: got %s, want %s", tc.set, got, tc.want)
			}
		})
	}
}

// TestLoad_WeChatPayMock mirrors TestLoad_WeChatOAuthMock for the
// pay-channel toggle. Same strict "1" semantics; no string-true alias
// (operators who write WECHAT_PAY_MOCK=true by accident must NOT enable
// mock mode).
func TestLoad_WeChatPayMock(t *testing.T) {
	cases := []struct {
		name, set, want string
	}{
		{"unset → false", "", "false"},
		{"=1 → true", "1", "true"},
		{"=0 → false", "0", "false"},
		{"=true (literal) → false", "true", "false"},
		{"=random → false", "xxx", "false"},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			orig, had := os.LookupEnv("WECHAT_PAY_MOCK")
			if tc.set != "" {
				os.Setenv("WECHAT_PAY_MOCK", tc.set)
			} else {
				os.Unsetenv("WECHAT_PAY_MOCK")
			}
			t.Cleanup(func() {
				if had {
					os.Setenv("WECHAT_PAY_MOCK", orig)
				} else {
					os.Unsetenv("WECHAT_PAY_MOCK")
				}
			})
			cfg := Load()
			got := "false"
			if cfg.WeChatPayMock {
				got = "true"
			}
			if got != tc.want {
				t.Errorf("WeChatPayMock with %q: got %s, want %s", tc.set, got, tc.want)
			}
		})
	}
}

// TestLoad_WeChatPayMchID covers WECHAT_PAY_MCH_ID resolution: empty
// by default, populated when set. The Validate()-level guard is
// exercised in TestValidate_WeChatPayMchID.
func TestLoad_WeChatPayMchID(t *testing.T) {
	orig, had := os.LookupEnv("WECHAT_PAY_MCH_ID")
	os.Unsetenv("WECHAT_PAY_MCH_ID")
	t.Cleanup(func() {
		if had {
			os.Setenv("WECHAT_PAY_MCH_ID", orig)
		} else {
			os.Unsetenv("WECHAT_PAY_MCH_ID")
		}
	})

	if got := Load().WeChatPayMchID; got != "" {
		t.Errorf("default WeChatPayMchID = %q, want empty", got)
	}

	os.Setenv("WECHAT_PAY_MCH_ID", "1900000001")
	if got := Load().WeChatPayMchID; got != "1900000001" {
		t.Errorf("WeChatPayMchID override: got %q, want 1900000001", got)
	}
}

// TestValidate_WeChatReal_AllSixRequired covers the 6-tuple guard for
// real-mode WeChat Pay: in real mode (mock=false), the configuration must
// provide all six env vars — MCH_ID, APIv3_KEY, APP_ID, MCH_PRIVATE_KEY_PATH,
// MCH_CERT_PATH, NOTIFY_URL. Each row omits exactly one of the 4 newer envs
// and expects Validate() to error. The two existing MCH_ID/APIv3_KEY rules
// are also covered elsewhere; this test pins the partial-tuple arm.
func TestValidate_WeChatReal_AllSixRequired(t *testing.T) {
	cases := []struct {
		name string
		env  map[string]string
	}{
		{"missing app id", map[string]string{
			"WECHAT_PAY_MCH_ID": "123", "WECHAT_PAY_API_V3_KEY": "k",
			"WECHAT_PAY_MCH_PRIVATE_KEY_PATH": "/k", "WECHAT_PAY_MCH_CERT_PATH": "/c",
			"WECHAT_PAY_NOTIFY_URL": "https://x/cb",
		}},
		{"missing private key path", map[string]string{
			"WECHAT_PAY_MCH_ID": "123", "WECHAT_PAY_API_V3_KEY": "k",
			"WECHAT_PAY_APP_ID": "wxabc", "WECHAT_PAY_MCH_CERT_PATH": "/c",
			"WECHAT_PAY_NOTIFY_URL": "https://x/cb",
		}},
		{"missing cert path", map[string]string{
			"WECHAT_PAY_MCH_ID": "123", "WECHAT_PAY_API_V3_KEY": "k",
			"WECHAT_PAY_APP_ID": "wxabc", "WECHAT_PAY_MCH_PRIVATE_KEY_PATH": "/k",
			"WECHAT_PAY_NOTIFY_URL": "https://x/cb",
		}},
		{"missing notify url", map[string]string{
			"WECHAT_PAY_MCH_ID": "123", "WECHAT_PAY_API_V3_KEY": "k",
			"WECHAT_PAY_APP_ID": "wxabc", "WECHAT_PAY_MCH_PRIVATE_KEY_PATH": "/k",
			"WECHAT_PAY_MCH_CERT_PATH": "/c",
		}},
		{"only private key path, all else empty", map[string]string{
			"WECHAT_PAY_MCH_PRIVATE_KEY_PATH": "/k",
		}},
		{"only cert path, all else empty", map[string]string{
			"WECHAT_PAY_MCH_CERT_PATH": "/c",
		}},
		{"only notify url, all else empty", map[string]string{
			"WECHAT_PAY_NOTIFY_URL": "https://x/cb",
		}},
		{"private key + cert set, no MCH_ID/APIv3Key", map[string]string{
			"WECHAT_PAY_MCH_PRIVATE_KEY_PATH": "/k",
			"WECHAT_PAY_MCH_CERT_PATH":        "/c",
			"WECHAT_PAY_NOTIFY_URL":           "https://x/cb",
		}},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			// Wipe any leftover WeChat + state-secret env vars so the test
			// isolates the new 4-env check (otherwise Validate fails on
			// OAUTH_STATE_SECRET first and the test "passes" for the wrong
			// reason).
			for _, k := range []string{
				"WECHAT_PAY_MCH_ID", "WECHAT_PAY_API_V3_KEY", "WECHAT_PAY_APP_ID",
				"WECHAT_PAY_MCH_PRIVATE_KEY_PATH", "WECHAT_PAY_MCH_CERT_PATH",
				"WECHAT_PAY_NOTIFY_URL", "WECHAT_PAY_MOCK",
				"OAUTH_STATE_SECRET",
			} {
				orig, had := os.LookupEnv(k)
				os.Unsetenv(k)
				if had {
					t.Cleanup(func() { os.Setenv(k, orig) })
				} else {
					t.Cleanup(func() { os.Unsetenv(k) })
				}
			}
			t.Setenv("OAUTH_STATE_SECRET", "test-state-secret-thirty-two-bytes-min-len")
			for k, v := range tc.env {
				t.Setenv(k, v)
			}
			c := Load()
			if err := c.Validate(); err == nil {
				t.Fatalf("Validate: expected error for %s, got nil", tc.name)
			}
		})
	}
}

// TestValidate_WeChatReal_AllSixSet_OK guards the all-six-set side of the
// real-mode tuple rule. All six fields together are a valid configuration.
func TestValidate_WeChatReal_AllSixSet_OK(t *testing.T) {
	t.Setenv("OAUTH_STATE_SECRET", "test-state-secret-thirty-two-bytes-min-len")
	t.Setenv("WECHAT_PAY_MOCK", "0")
	t.Setenv("WECHAT_PAY_MCH_ID", "1900000001")
	t.Setenv("WECHAT_PAY_API_V3_KEY", "0123456789abcdef0123456789abcdef")
	t.Setenv("WECHAT_PAY_APP_ID", "wx1900000109")
	t.Setenv("WECHAT_PAY_MCH_PRIVATE_KEY_PATH", "/k")
	t.Setenv("WECHAT_PAY_MCH_CERT_PATH", "/c")
	t.Setenv("WECHAT_PAY_NOTIFY_URL", "https://x/cb")

	c := Load()
	if err := c.Validate(); err != nil {
		t.Fatalf("Validate with all 6 set: got %v, want nil", err)
	}
}

// TestValidate_WeChatMock_AllowsEmpty confirms that mock-mode deployments
// (WECHAT_PAY_MOCK=1) may leave all six WeChat Pay env vars unset — the
// mock short-circuits both the inbound webhook verification and the
// outbound signing path, so there is no material to load.
func TestValidate_WeChatMock_AllowsEmpty(t *testing.T) {
	t.Setenv("OAUTH_STATE_SECRET", "test-state-secret-thirty-two-bytes-min-len")
	t.Setenv("APP_ENV", "dev") // mock switches require a non-production APP_ENV
	t.Setenv("WECHAT_PAY_MOCK", "1")
	// No wechat pay envs at all — mock mode must not block boot.
	c := Load()
	if err := c.Validate(); err != nil {
		t.Fatalf("Validate in mock mode: %v", err)
	}
}

// TestValidate_WeChatReal_APIv3KeyWrongLength confirms that when real mode
// is enabled AND the APIv3 key is set, it must be exactly 32 bytes.
// Used for AES-GCM (16/24/32-byte keys) and as an HMAC-SHA256 key in the
// inbound webhook signature verifier. Wrong-sized values would silently
// misalign AES block boundaries at request time.
func TestValidate_WeChatReal_APIv3KeyWrongLength(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		key  string
	}{
		{"too short", "short"},
		{"too long", strings.Repeat("a", 33)},
		{"31 bytes", strings.Repeat("a", 31)},
		{"33 bytes", strings.Repeat("a", 33)},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := validRealWeChatConfig()
			cfg.WeChatAPIv3Key = tc.key
			err := cfg.Validate()
			if err == nil {
				t.Fatalf("expected error for APIv3Key=%q (len %d)", tc.key, len(tc.key))
			}
			if !strings.Contains(err.Error(), "exactly 32 bytes") {
				t.Errorf("error message missing 'exactly 32 bytes': %v", err)
			}
		})
	}
}

// validRealWeChatConfig builds a baseline Config that satisfies every
// required field for real-mode WeChat Pay. Tests then mutate one field
// at a time to exercise Validate()'s error branches.
func validRealWeChatConfig() *Config {
	return &Config{
		DatabaseURL:                "postgres://x",
		RSAPrivate:                 "priv",
		RSAPublic:                  "pub",
		JWTAccessTTL:               15 * time.Minute,
		JWTRefreshTTL:              168 * time.Hour,
		OrderExpiryDuration:        30 * time.Minute,
		SweeperInterval:            1 * time.Minute,
		UsageTokenBucketSize:       "hour",
		UsageTokenRetentionDays:    180,
		UsageTokenExportMaxRows:    500000,
		OAuthStateSecret:           "test-state-secret-thirty-two-bytes-min-len",
		WeChatAPIv3Key:             "0123456789abcdef0123456789abcdef", // 32 bytes
		WeChatPayMchID:             "1900000001",
		WeChatPayAppID:             "wx1900000109",
		WeChatPayMchPrivateKeyPath: "/k",
		WeChatPayMchCertPath:       "/c",
		WeChatPayNotifyURL:         "https://x/cb",
		InferenceRecoveryGrace:     15 * time.Minute,
	}
}

// TestValidate_WeChatPayMchID exercises the production guard:
// WECHAT_PAY_MCH_ID is required when WECHAT_PAY_MOCK is unset / "0",
// but mock mode is allowed to leave it blank.
func TestValidate_WeChatPayMchID(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			DatabaseURL:             "postgres://x",
			RSAPrivate:              "priv",
			RSAPublic:               "pub",
			JWTAccessTTL:            15 * time.Minute,
			JWTRefreshTTL:           168 * time.Hour,
			OrderExpiryDuration:     30 * time.Minute,
			SweeperInterval:         1 * time.Minute,
			UsageTokenBucketSize:    "hour",
			UsageTokenRetentionDays: 180,
			UsageTokenExportMaxRows: 500000,
			OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
			InferenceRecoveryGrace:  15 * time.Minute,
		}
	}

	t.Run("real mode, empty MCH_ID + APIv3Key set → error (symmetric rule)", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = false
		cfg.WeChatPayMchID = ""
		cfg.WeChatAPIv3Key = "0123456789abcdef0123456789abcdef"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_MCH_ID") {
			t.Errorf("err = %v, want one mentioning WECHAT_PAY_MCH_ID", err)
		}
	})

	t.Run("real mode, populated MCH_ID → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = false
		cfg.WeChatAPIv3Key = ""
		cfg.WeChatPayMchID = ""
		if err := cfg.Validate(); err != nil {
			t.Errorf("deployments without WeChat Pay should pass, got: %v", err)
		}
	})

	t.Run("real mode + MCH_ID set, empty APIv3Key → error", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = false
		cfg.WeChatAPIv3Key = ""
		cfg.WeChatPayMchID = "1900000001"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_API_V3_KEY") {
			t.Errorf("MCH_ID-without-APIv3Key should be rejected, got: %v", err)
		}
	})

	t.Run("real mode + APIv3Key, populated MCH_ID → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = false
		cfg.WeChatAPIv3Key = "0123456789abcdef0123456789abcdef"
		cfg.WeChatPayMchID = "1900000001"
		cfg.WeChatPayAppID = "wx1900000109"
		cfg.WeChatPayMchPrivateKeyPath = "/k"
		cfg.WeChatPayMchCertPath = "/c"
		cfg.WeChatPayNotifyURL = "https://x/cb"
		if err := cfg.Validate(); err != nil {
			t.Errorf("unexpected error: %v", err)
		}
	})

	t.Run("mock mode, empty MCH_ID → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.AppEnv = "dev" // mock switches require a non-production APP_ENV
		cfg.WeChatPayMock = true
		cfg.WeChatPayMchID = ""
		if err := cfg.Validate(); err != nil {
			t.Errorf("mock mode should allow empty MCH_ID, got: %v", err)
		}
	})
}

func TestParseDurationOr(t *testing.T) {
	t.Parallel()
	t.Run("valid → parsed value", func(t *testing.T) {
		t.Parallel()
		got := parseDurationOr("5m", 99*time.Minute)
		if got != 5*time.Minute {
			t.Errorf("got %v, want 5m", got)
		}
	})
	t.Run("invalid → fallback", func(t *testing.T) {
		t.Parallel()
		got := parseDurationOr("not-a-duration", 7*time.Second)
		if got != 7*time.Second {
			t.Errorf("got %v, want fallback", got)
		}
	})
	t.Run("empty → fallback", func(t *testing.T) {
		t.Parallel()
		got := parseDurationOr("", 99*time.Hour)
		if got != 99*time.Hour {
			t.Errorf("got %v, want fallback", got)
		}
	})
}

// TestValidate_MockModeProductionGuards covers the startup hard-fail rules
// for the dev/e2e escape hatches (test login, WeChat OAuth mock, WeChat Pay
// mock): each bypasses a real security boundary, so combining any of them
// with a production signal (APP_ENV=prod — the primary signal, independent
// of PayPal; PAYPAL_ENV=live; or fully-populated real credentials) must
// refuse to start.
func TestValidate_DatabaseURLSSLModeProductionGuard(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			RSAPrivate:              "priv",
			RSAPublic:               "pub",
			JWTAccessTTL:            15 * time.Minute,
			JWTRefreshTTL:           168 * time.Hour,
			OrderExpiryDuration:     30 * time.Minute,
			SweeperInterval:         1 * time.Minute,
			UsageTokenBucketSize:    "hour",
			UsageTokenRetentionDays: 180,
			UsageTokenExportMaxRows: 500000,
			OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
			InferenceRecoveryGrace:  15 * time.Minute,
			AppEnv:                  "prod",
		}
	}

	t.Run("remote host + sslmode=disable → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.DatabaseURL = "postgres://user:pass@db.internal:5432/yunhou?sslmode=disable"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "sslmode=disable") {
			t.Errorf("want sslmode=disable rejection, got: %v", err)
		}
	})

	t.Run("remote host + sslmode=require → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.DatabaseURL = "postgres://user:pass@db.internal:5432/yunhou?sslmode=require"
		if err := cfg.Validate(); err != nil {
			t.Errorf("remote TLS DSN should validate, got: %v", err)
		}
	})

	t.Run("loopback + sslmode=disable → ok (本机 PG / 本机隧道豁免)", func(t *testing.T) {
		t.Parallel()
		for _, dsn := range []string{
			"postgres://localhost/yunhou_users?sslmode=disable",
			"postgres://user:pass@127.0.0.1:5432/yunhou?sslmode=disable",
			"postgres://user:pass@[::1]:5432/yunhou?sslmode=disable",
		} {
			cfg := base()
			cfg.DatabaseURL = dsn
			if err := cfg.Validate(); err != nil {
				t.Errorf("loopback DSN %q should validate, got: %v", dsn, err)
			}
		}
	})

	t.Run("compose 服务名（单标签）+ sslmode=disable → ok (docker 单机内网豁免)", func(t *testing.T) {
		t.Parallel()
		// cn-prod / intl-prod 的实际形态：host 是 compose 服务名 postgres，
		// PG 容器默认 ssl=off。单标签名只能经 docker 内嵌 DNS 解析到同机
		// 容器，与 loopback 同等信任面。
		for _, dsn := range []string{
			"postgres://user:pass@postgres:5432/yunhou_users?sslmode=disable",
			"postgres://user:pass@db/yunhou_users?sslmode=disable",
		} {
			cfg := base()
			cfg.DatabaseURL = dsn
			if err := cfg.Validate(); err != nil {
				t.Errorf("compose service-name DSN %q should validate, got: %v", dsn, err)
			}
		}
	})

	t.Run("私有网段 IP + sslmode=disable → rejected (可能是跨机 LAN DB)", func(t *testing.T) {
		t.Parallel()
		for _, dsn := range []string{
			"postgres://user:pass@10.0.0.5:5432/yunhou?sslmode=disable",
			"postgres://user:pass@172.18.0.2:5432/yunhou?sslmode=disable",
			"postgres://user:pass@192.168.1.10:5432/yunhou?sslmode=disable",
		} {
			cfg := base()
			cfg.DatabaseURL = dsn
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), "sslmode=disable") {
				t.Errorf("private-IP DSN %q: want sslmode=disable rejection, got: %v", dsn, err)
			}
		}
	})

	t.Run("非 URL 形式 DSN 同样受守卫约束", func(t *testing.T) {
		t.Parallel()
		rejected := []string{
			// keyword 形式 + 远端多标签域名
			"host=db.internal port=5432 dbname=yunhou sslmode=disable user=u password=p",
			// keyword 形式 + 带空格引号值（password='a b' 不得让守卫漏判）
			"host=db.internal dbname=yunhou sslmode=disable user=u password='a b'",
			// keyword 形式 + 私有网段 IP
			"host=10.0.0.5 dbname=yunhou sslmode=disable",
			// host 进 query 的 URL 变体 + 远端域名
			"postgres:///yunhou?host=db.internal&sslmode=disable",
		}
		for _, dsn := range rejected {
			cfg := base()
			cfg.DatabaseURL = dsn
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), "sslmode=disable") {
				t.Errorf("DSN %q: want sslmode=disable rejection, got: %v", dsn, err)
			}
		}
		allowed := []string{
			// keyword 形式 + compose 服务名（单标签）
			"host=postgres dbname=yunhou sslmode=disable user=u",
			// keyword 形式 + 带空格引号值 + compose 服务名
			"host=postgres dbname=yunhou sslmode=disable password='a b'",
			// keyword 形式 + loopback
			"host=127.0.0.1 dbname=yunhou sslmode=disable",
			// keyword 形式 + unix socket 路径
			"host=/var/run/postgresql dbname=yunhou sslmode=disable",
			// host 进 query + compose 服务名
			"postgres:///yunhou?host=postgres&sslmode=disable",
		}
		for _, dsn := range allowed {
			cfg := base()
			cfg.DatabaseURL = dsn
			if err := cfg.Validate(); err != nil {
				t.Errorf("DSN %q should validate, got: %v", dsn, err)
			}
		}
	})

	t.Run("staging + remote sslmode=disable → ok (非生产跳过守卫)", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.AppEnv = "staging"
		cfg.DatabaseURL = "postgres://user:pass@db.internal:5432/yunhou?sslmode=disable"
		if err := cfg.Validate(); err != nil {
			t.Errorf("staging remote DSN should validate, got: %v", err)
		}
	})

	t.Run("non-production env + remote sslmode=disable → ok (dev 不拦)", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.AppEnv = "dev"
		cfg.DatabaseURL = "postgres://user:pass@db.internal:5432/yunhou?sslmode=disable"
		if err := cfg.Validate(); err != nil {
			t.Errorf("dev remote DSN should validate, got: %v", err)
		}
	})
}

func TestValidate_MockModeProductionGuards(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			DatabaseURL:             "postgres://x",
			RSAPrivate:              "priv",
			RSAPublic:               "pub",
			JWTAccessTTL:            15 * time.Minute,
			JWTRefreshTTL:           168 * time.Hour,
			OrderExpiryDuration:     30 * time.Minute,
			SweeperInterval:         1 * time.Minute,
			UsageTokenBucketSize:    "hour",
			UsageTokenRetentionDays: 180,
			UsageTokenExportMaxRows: 500000,
			OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
			InferenceRecoveryGrace:  15 * time.Minute,
			AppEnv:                  "dev",
			// WeChat Pay disabled (all six fields empty) — valid real mode.
		}
	}

	t.Run("mock flags without production signals → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalL3E2EMode = true
		cfg.WeChatPayMock = true
		cfg.WeChatOAuthMock = true
		if err := cfg.Validate(); err != nil {
			t.Errorf("dev/e2e combination should validate, got: %v", err)
		}
	})

	t.Run("mock flags with APP_ENV unset (zero value) → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.AppEnv = "" // Load() defaults unset APP_ENV to "prod" — both are production
		cfg.WeChatPayMock = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_MOCK") {
			t.Errorf("want WECHAT_PAY_MOCK rejection, got: %v", err)
		}
	})

	t.Run("mock flags with APP_ENV=production → rejected", func(t *testing.T) {
		t.Parallel()
		for _, env := range []string{"prod", "production"} {
			for switchName, enable := range map[string]func(*Config){
				"PAYPAL_L3_E2E_MODE": func(c *Config) { c.PaypalL3E2EMode = true },
				"WECHAT_PAY_MOCK":    func(c *Config) { c.WeChatPayMock = true },
				"WECHAT_OAUTH_MOCK":  func(c *Config) { c.WeChatOAuthMock = true },
			} {
				cfg := base()
				cfg.AppEnv = env
				enable(cfg)
				err := cfg.Validate()
				if err == nil || !strings.Contains(err.Error(), switchName) {
					t.Errorf("APP_ENV=%s: want %s rejection, got: %v", env, switchName, err)
				}
			}
		}
	})

	t.Run("mock flags with APP_ENV=staging → ok", func(t *testing.T) {
		t.Parallel()
		for _, env := range []string{"staging", "dev", "test"} {
			cfg := base()
			cfg.AppEnv = env
			cfg.PaypalL3E2EMode = true
			cfg.WeChatPayMock = true
			cfg.WeChatOAuthMock = true
			if err := cfg.Validate(); err != nil {
				t.Errorf("APP_ENV=%s: dev/staging combination should validate, got: %v", env, err)
			}
		}
	})

	t.Run("test login + PAYPAL_ENV=live → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalEnv = "live"
		cfg.PaypalL3E2EMode = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "PAYPAL_L3_E2E_MODE") {
			t.Errorf("want PAYPAL_L3_E2E_MODE rejection, got: %v", err)
		}
	})

	t.Run("wechat pay mock + PAYPAL_ENV=live → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalEnv = "live"
		cfg.WeChatPayMock = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_MOCK") {
			t.Errorf("want WECHAT_PAY_MOCK rejection, got: %v", err)
		}
	})

	t.Run("wechat oauth mock + PAYPAL_ENV=live → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalEnv = "live"
		cfg.WeChatOAuthMock = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_OAUTH_MOCK") {
			t.Errorf("want WECHAT_OAUTH_MOCK rejection, got: %v", err)
		}
	})

	t.Run("mock flags + PADDLE_ENV=live → rejected", func(t *testing.T) {
		t.Parallel()
		// PADDLE_ENV=live is an independent production signal: a staging
		// APP_ENV must not let the mock switches through on a live-billing
		// host. The guard fires before the PADDLE_API_KEY/secret
		// requirements, so the bare env is enough to reach it.
		for switchName, enable := range map[string]func(*Config){
			"PAYPAL_L3_E2E_MODE": func(c *Config) { c.PaypalL3E2EMode = true },
			"WECHAT_PAY_MOCK":    func(c *Config) { c.WeChatPayMock = true },
			"WECHAT_OAUTH_MOCK":  func(c *Config) { c.WeChatOAuthMock = true },
		} {
			cfg := base()
			cfg.AppEnv = "staging"
			cfg.PaddleEnv = "live"
			enable(cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), switchName) {
				t.Errorf("PADDLE_ENV=live: want %s rejection, got: %v", switchName, err)
			}
		}
	})

	t.Run("PADDLE_ENV=live without mock flags → ok", func(t *testing.T) {
		t.Parallel()
		// Control: the guard must not reject a legitimate live Paddle
		// deployment (validPaddleConfig: AppEnv=staging, full real tuple).
		if err := validPaddleConfig().Validate(); err != nil {
			t.Errorf("legitimate PADDLE_ENV=live config should validate, got: %v", err)
		}
	})

	t.Run("wechat pay mock + full real wechat credentials → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = true
		cfg.WeChatPayMchID = "1900000001"
		cfg.WeChatAPIv3Key = "0123456789abcdef0123456789abcdef"
		cfg.WeChatPayAppID = "wx1900000109"
		cfg.WeChatPayMchPrivateKeyPath = "/k"
		cfg.WeChatPayMchCertPath = "/c"
		cfg.WeChatPayNotifyURL = "https://x/cb"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_MOCK") {
			t.Errorf("want WECHAT_PAY_MOCK rejection, got: %v", err)
		}
	})

	t.Run("wechat oauth mock + full real wechat credentials → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatOAuthMock = true
		cfg.WeChatPayMchID = "1900000001"
		cfg.WeChatAPIv3Key = "0123456789abcdef0123456789abcdef"
		cfg.WeChatPayAppID = "wx1900000109"
		cfg.WeChatPayMchPrivateKeyPath = "/k"
		cfg.WeChatPayMchCertPath = "/c"
		cfg.WeChatPayNotifyURL = "https://x/cb"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_OAUTH_MOCK") {
			t.Errorf("want WECHAT_OAUTH_MOCK rejection, got: %v", err)
		}
	})

	t.Run("test login + real paypal client credentials → rejected", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalL3E2EMode = true
		cfg.PaypalClientID = "paypal-real-client-id"
		cfg.PaypalClientSecret = "paypal-real-client-secret"
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "PAYPAL_L3_E2E_MODE") {
			t.Errorf("want PAYPAL_L3_E2E_MODE rejection, got: %v", err)
		}
	})

	t.Run("test login + only paypal client id → ok", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.PaypalL3E2EMode = true
		cfg.PaypalClientID = "paypal-real-client-id"
		if err := cfg.Validate(); err != nil {
			t.Errorf("partial PayPal creds with e2e mode should validate, got: %v", err)
		}
	})

	t.Run("mock + partial wechat credentials → ok (staging form)", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.WeChatPayMock = true
		cfg.WeChatPayMchID = "1900000001"
		if err := cfg.Validate(); err != nil {
			t.Errorf("partial creds in mock mode should validate, got: %v", err)
		}
	})
}

// TestConfig_CNProd_RefusesMockSwitches simulates the cn-prod deployment
// exactly as audited (audit C-1): a WeChat-Pay production host with NO
// PAYPAL_ENV configured, real WeChat Pay merchant credentials fully
// populated, and APP_ENV=prod. Before the fix the production guard hung off
// PAYPAL_ENV=live, which never fires here — every mock/backdoor switch ran
// unguarded. Now startup must refuse for each switch.
func TestConfig_CNProd_RefusesMockSwitches(t *testing.T) {
	t.Parallel()
	cnProd := func() *Config {
		return &Config{
			DatabaseURL:             "postgres://x",
			RSAPrivate:              "priv",
			RSAPublic:               "pub",
			JWTAccessTTL:            15 * time.Minute,
			JWTRefreshTTL:           168 * time.Hour,
			OrderExpiryDuration:     30 * time.Minute,
			SweeperInterval:         1 * time.Minute,
			UsageTokenBucketSize:    "hour",
			UsageTokenRetentionDays: 180,
			UsageTokenExportMaxRows: 500000,
			OAuthStateSecret:        "test-state-secret-thirty-two-bytes-min-len",
			InferenceRecoveryGrace:  15 * time.Minute,
			AppEnv:                  "prod",
			// cn-prod: WeChat-Pay deployment, PayPal never configured.
			PaypalEnv: "",
			// Real WeChat Pay credentials fully configured.
			WeChatPayMchID:             "1900000001",
			WeChatAPIv3Key:             "0123456789abcdef0123456789abcdef",
			WeChatPayAppID:             "wx1900000109",
			WeChatPayMchPrivateKeyPath: "/k",
			WeChatPayMchCertPath:       "/c",
			WeChatPayNotifyURL:         "https://x/cb",
		}
	}

	t.Run("WECHAT_PAY_MOCK on → startup refuses", func(t *testing.T) {
		t.Parallel()
		cfg := cnProd()
		cfg.WeChatPayMock = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_PAY_MOCK") {
			t.Errorf("cn-prod: want WECHAT_PAY_MOCK rejection, got: %v", err)
		}
	})

	t.Run("WECHAT_OAUTH_MOCK on → startup refuses", func(t *testing.T) {
		t.Parallel()
		cfg := cnProd()
		cfg.WeChatOAuthMock = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "WECHAT_OAUTH_MOCK") {
			t.Errorf("cn-prod: want WECHAT_OAUTH_MOCK rejection, got: %v", err)
		}
	})

	t.Run("PAYPAL_L3_E2E_MODE on → startup refuses", func(t *testing.T) {
		t.Parallel()
		cfg := cnProd()
		cfg.PaypalL3E2EMode = true
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "PAYPAL_L3_E2E_MODE") {
			t.Errorf("cn-prod: want PAYPAL_L3_E2E_MODE rejection, got: %v", err)
		}
	})

	t.Run("all switches off → startup passes", func(t *testing.T) {
		t.Parallel()
		if err := cnProd().Validate(); err != nil {
			t.Errorf("cn-prod with all switches off should start, got: %v", err)
		}
	})
}

// TestIsProductionEnv pins the APP_ENV classification used to gate the
// mock/backdoor switches: only the explicit non-production allowlist passes;
// everything else (including unset/empty and unrecognized values) is
// production — fail closed.
func TestIsProductionEnv(t *testing.T) {
	t.Parallel()
	for _, env := range []string{"dev", "development", "staging", "test", "local", "e2e", " DEV ", "Staging"} {
		if IsProductionEnv(env) {
			t.Errorf("IsProductionEnv(%q) = true, want false", env)
		}
	}
	for _, env := range []string{"prod", "production", "", "prd", "PROD", "unknown-env", "production-cn"} {
		if !IsProductionEnv(env) {
			t.Errorf("IsProductionEnv(%q) = false, want true", env)
		}
	}
}

// TestValidate_LLMCatalog walks the multi-model catalog branch: a malformed
// LLM_PROVIDERS_JSON must kill the process at boot (fail-fast on operator
// typos, DisallowUnknownFields + referential integrity live in
// llm.ParseCatalog), an empty string stays valid (back-compat with the
// legacy DEEPSEEK_* triple), and a well-formed catalog validates.
func TestValidate_LLMCatalog(t *testing.T) {
	t.Parallel()
	base := func() *Config {
		return &Config{
			DatabaseURL:                "postgres://x",
			RSAPrivate:                 "priv",
			RSAPublic:                  "pub",
			JWTAccessTTL:               15 * time.Minute,
			JWTRefreshTTL:              168 * time.Hour,
			OrderExpiryDuration:        30 * time.Minute,
			SweeperInterval:            1 * time.Minute,
			UsageTokenBucketSize:       "hour",
			UsageTokenRetentionDays:    180,
			UsageTokenExportMaxRows:    500000,
			OAuthStateSecret:           "test-state-secret-thirty-two-bytes-min-len",
			WeChatAPIv3Key:             "0123456789abcdef0123456789abcdef",
			WeChatPayMchID:             "1900000001",
			WeChatPayAppID:             "wx1900000109",
			WeChatPayMchPrivateKeyPath: "/etc/wechat/apiclient_key.pem",
			WeChatPayMchCertPath:       "/etc/wechat/apiclient_cert.pem",
			WeChatPayNotifyURL:         "https://example.com/webhooks/payment/wechat_pay",
			InferenceRecoveryGrace:     15 * time.Minute,
		}
	}

	// Empty catalog = legacy DEEPSEEK_* back-compat path; always valid here.
	if err := base().Validate(); err != nil {
		t.Fatalf("empty catalog: want nil, got %v", err)
	}

	cases := []struct {
		name      string
		json      string
		needleSub string
	}{
		{"not json at all", `{`, "LLM_PROVIDERS_JSON"},
		{"unknown field rejected", `{"bogus": true}`, "LLM_PROVIDERS_JSON"},
		{"empty providers", `{"providers":{},"models":{"m":{"provider":"p","upstream_model":"u"}}}`, "providers must not be empty"},
		{"model references unknown provider", `{"providers":{"p":{"protocol":"openai","base_url":"https://x.example","api_keys":["k"]}},"models":{"m":{"provider":"nope","upstream_model":"u"}}}`, "unknown provider"},
		{"bad provider base_url", `{"providers":{"p":{"protocol":"openai","base_url":"not a url","api_keys":["k"]}},"models":{"m":{"provider":"p","upstream_model":"u"}}}`, "absolute http(s) URL"},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			cfg := base()
			cfg.LLMProvidersJSON = tc.json
			err := cfg.Validate()
			if err == nil {
				t.Fatal("want error, got nil")
			}
			if !strings.Contains(err.Error(), tc.needleSub) {
				t.Errorf("error message missing %q: %v", tc.needleSub, err)
			}
		})
	}

	t.Run("valid catalog accepted", func(t *testing.T) {
		t.Parallel()
		cfg := base()
		cfg.LLMProvidersJSON = `{"providers":{"p":{"protocol":"openai","base_url":"https://x.example","api_keys":["k"]}},"models":{"m":{"provider":"p","upstream_model":"u"}}}`
		if err := cfg.Validate(); err != nil {
			t.Errorf("valid catalog rejected: %v", err)
		}
	})
}

// TestLoad_DashboardAppIDs covers the audit-I-2 allowlist parsing:
// comma-separated env, whitespace trimming, empty items dropped, and an
// unset env yielding a nil (empty) list — the value the cmd/server
// startup gate refuses to run with.
func TestLoad_DashboardAppIDs(t *testing.T) {
	orig, had := os.LookupEnv("DASHBOARD_APP_IDS")
	os.Unsetenv("DASHBOARD_APP_IDS")
	t.Cleanup(func() {
		if had {
			os.Setenv("DASHBOARD_APP_IDS", orig)
		} else {
			os.Unsetenv("DASHBOARD_APP_IDS")
		}
	})

	t.Run("unset yields empty list", func(t *testing.T) {
		if got := Load().DashboardAppIDs; len(got) != 0 {
			t.Errorf("unset: got %v, want empty", got)
		}
	})

	t.Run("csv parsed with trimming", func(t *testing.T) {
		t.Setenv("DASHBOARD_APP_IDS", " yundash , yundian ,, ")
		got := Load().DashboardAppIDs
		want := []string{"yundash", "yundian"}
		if len(got) != len(want) {
			t.Fatalf("got %v, want %v", got, want)
		}
		for i := range want {
			if got[i] != want[i] {
				t.Errorf("index %d: got %q, want %q", i, got[i], want[i])
			}
		}
	})
}

// I-6:生命周期门开关默认观察(关闭),仅 INFERENCE_LIFECYCLE_ENFORCE=1 切强制。
func TestLoad_LifecycleEnforce(t *testing.T) {
	orig, had := os.LookupEnv("INFERENCE_LIFECYCLE_ENFORCE")
	os.Unsetenv("INFERENCE_LIFECYCLE_ENFORCE")
	t.Cleanup(func() {
		if had {
			os.Setenv("INFERENCE_LIFECYCLE_ENFORCE", orig)
		} else {
			os.Unsetenv("INFERENCE_LIFECYCLE_ENFORCE")
		}
	})

	if Load().InferenceLifecycleEnforce {
		t.Error("unset: want observe mode (false)")
	}
	t.Setenv("INFERENCE_LIFECYCLE_ENFORCE", "1")
	if !Load().InferenceLifecycleEnforce {
		t.Error(`"1": want enforce mode (true)`)
	}
	t.Setenv("INFERENCE_LIFECYCLE_ENFORCE", "true")
	if Load().InferenceLifecycleEnforce {
		t.Error(`"true" is not the accepted spelling; only "1" enables enforce`)
	}
}

// ============================================================================
// Paddle Billing channel (docs/plans/2026-10-01-paddle-integration-research.md)
// ============================================================================

// validPaddleConfig returns a non-production config with a complete real-mode
// Paddle tuple (env + api key + webhook secret + price map).
func validPaddleConfig() *Config {
	c := validRealWeChatConfig()
	c.AppEnv = "staging"
	c.PaddleEnv = "live"
	c.PaddleAPIKey = "pdl_live_apikey_01m3v04av1tyfjjnx6s9cnssg5_xxx"
	c.PaddleWebhookSecret = "pdl_ntfset_xxx"
	c.PaddlePricesJSON = `{"monthly_usd":"pri_01m36ttg84y5favjtgdjwhy76p","yearly_usd":"pri_01m36tvbr7pjg4g70bjhx2mq42"}`
	return c
}

func TestValidate_PaddleDisabledByDefault(t *testing.T) {
	t.Parallel()
	if err := validRealWeChatConfig().Validate(); err != nil {
		t.Fatalf("empty PADDLE_* must stay valid: %v", err)
	}
}

func TestValidate_PaddleCredentialsWithoutEnv(t *testing.T) {
	t.Parallel()
	// Secret/key set without PADDLE_ENV: main.go wires the webhook
	// verifier on the secret alone, so this half-configured state would
	// accept webhooks while the paddle client stays nil — orders refused
	// and every renewal 500ing forever. Must fail fast at boot.
	c := validPaddleConfig()
	c.PaddleEnv = ""
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_ENV") {
		t.Fatalf("expected PADDLE_ENV required when credentials are set, got %v", err)
	}

	c = validRealWeChatConfig()
	c.AppEnv = "staging"
	c.PaddleClientToken = "test_client_token"
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_ENV") {
		t.Fatalf("expected PADDLE_ENV required when client token is set, got %v", err)
	}
}

func TestValidate_PaddleEnvInvalid(t *testing.T) {
	t.Parallel()
	c := validPaddleConfig()
	c.PaddleEnv = "staging"
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_ENV") {
		t.Fatalf("expected PADDLE_ENV error, got %v", err)
	}
}

func TestValidate_PaddleRealModeRequiresTuple(t *testing.T) {
	t.Parallel()

	c := validPaddleConfig()
	c.PaddleAPIKey = ""
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_API_KEY") {
		t.Fatalf("expected PADDLE_API_KEY required, got %v", err)
	}

	c = validPaddleConfig()
	c.PaddleWebhookSecret = ""
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_WEBHOOK_SECRET") {
		t.Fatalf("expected PADDLE_WEBHOOK_SECRET required, got %v", err)
	}

	c = validPaddleConfig()
	c.PaddlePricesJSON = ""
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_PRICES_JSON") {
		t.Fatalf("expected PADDLE_PRICES_JSON required, got %v", err)
	}

	c = validPaddleConfig()
	c.PaddlePricesJSON = `{"monthly_usd":"not-a-price-id"}`
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "pri_") {
		t.Fatalf("expected price_id prefix validation, got %v", err)
	}

	c = validPaddleConfig()
	c.PaddlePricesJSON = `{bad json`
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_PRICES_JSON") {
		t.Fatalf("expected JSON parse error, got %v", err)
	}
}

func TestValidate_PaddlePricesParse(t *testing.T) {
	t.Parallel()
	c := validPaddleConfig()
	if err := c.Validate(); err != nil {
		t.Fatalf("expected valid, got %v", err)
	}
	if c.PaddlePrices["monthly_usd"] != "pri_01m36ttg84y5favjtgdjwhy76p" {
		t.Fatalf("price map not populated: %v", c.PaddlePrices)
	}
}

func TestValidate_PaddleLegacyPricePlans(t *testing.T) {
	t.Parallel()
	cfg := validPaddleConfig()
	cfg.PaddleLegacyPricePlansJSON = `{"pri_old_monthly":"monthly_usd"}`
	if err := cfg.Validate(); err != nil {
		t.Fatalf("validate legacy mapping: %v", err)
	}
	if got := cfg.PaddleLegacyPricePlans["pri_old_monthly"]; got != "monthly_usd" {
		t.Fatalf("legacy monthly mapping = %q", got)
	}
	cfg.PaddleLegacyPricePlansJSON = `{"pri_old_monthly":"missing_plan"}`
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_LEGACY_PRICE_PLANS_JSON") {
		t.Fatalf("expected unmapped legacy plan error, got %v", err)
	}
}

func TestValidate_PaddleLegacyPricePlans_CurrentPriceOverlap(t *testing.T) {
	t.Parallel()
	cfg := validPaddleConfig()
	cfg.PaddlePricesJSON = `{"monthly":"pri_current_monthly","yearly":"pri_current_yearly"}`
	cfg.PaddleLegacyPricePlansJSON = `{"pri_current_monthly":"monthly"}`
	if err := cfg.Validate(); err != nil {
		t.Fatalf("same-plan alias should be valid: %v", err)
	}
	cfg.PaddleLegacyPricePlansJSON = `{"pri_current_monthly":"yearly"}`
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "different plan") {
		t.Fatalf("expected conflicting legacy alias error, got %v", err)
	}
}

func TestValidate_PaddleMockProductionGate(t *testing.T) {
	t.Parallel()

	c := validPaddleConfig()
	c.AppEnv = "prod"
	c.PaddleMock = true
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_MOCK") {
		t.Fatalf("expected PADDLE_MOCK + APP_ENV=prod to fail, got %v", err)
	}

	c = validPaddleConfig()
	c.AppEnv = "staging"
	c.PaddleMock = true
	c.PaddleEnv = ""
	c.PaddleAPIKey = ""
	c.PaddleWebhookSecret = ""
	c.PaddlePricesJSON = ""
	if err := c.Validate(); err != nil {
		t.Fatalf("mock-only deployment must pass under staging: %v", err)
	}
}

func TestValidate_PaddleMockWithLiveEnv(t *testing.T) {
	t.Parallel()
	c := validPaddleConfig()
	c.PaddleMock = true
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "PADDLE_ENV=live") {
		t.Fatalf("expected PADDLE_MOCK + PADDLE_ENV=live to fail, got %v", err)
	}
}

func TestValidate_PaddleMockWithRealKey(t *testing.T) {
	t.Parallel()
	c := validPaddleConfig()
	c.PaddleMock = true
	c.PaddleEnv = "sandbox"
	if err := c.Validate(); err == nil {
		t.Fatal("expected PADDLE_MOCK + PADDLE_API_KEY to fail")
	}
}

// TestLoad_UsageTokenConfig covers the kaya token-usage deployment knobs
// (usage-stats.md §3.1/§4.9): USAGE_TOKEN_BUCKET_SIZE defaults to "hour" and
// is enum-checked; USAGE_TOKEN_RETENTION_DAYS defaults to 180 and must be
// positive (0/负数会让 sweeper 清光全表或摄入把一切判 too_old).
func TestLoad_UsageTokenConfig(t *testing.T) {
	for _, k := range []string{"USAGE_TOKEN_BUCKET_SIZE", "USAGE_TOKEN_RETENTION_DAYS", "USAGE_TOKEN_EXPORT_MAX_ROWS"} {
		orig, had := os.LookupEnv(k)
		os.Unsetenv(k)
		if had {
			t.Cleanup(func() { os.Setenv(k, orig) })
		} else {
			t.Cleanup(func() { os.Unsetenv(k) })
		}
	}

	cfg := Load()
	if cfg.UsageTokenBucketSize != "hour" {
		t.Errorf("UsageTokenBucketSize default: got %q, want hour", cfg.UsageTokenBucketSize)
	}
	if cfg.UsageTokenRetentionDays != 180 {
		t.Errorf("UsageTokenRetentionDays default: got %d, want 180", cfg.UsageTokenRetentionDays)
	}
	if cfg.UsageTokenExportMaxRows != 500000 {
		t.Errorf("UsageTokenExportMaxRows default: got %d, want 500000", cfg.UsageTokenExportMaxRows)
	}

	t.Setenv("USAGE_TOKEN_BUCKET_SIZE", "day")
	t.Setenv("USAGE_TOKEN_RETENTION_DAYS", "90")
	t.Setenv("USAGE_TOKEN_EXPORT_MAX_ROWS", "1000")
	cfg = Load()
	if cfg.UsageTokenBucketSize != "day" || cfg.UsageTokenRetentionDays != 90 || cfg.UsageTokenExportMaxRows != 1000 {
		t.Errorf("override: got %q/%d/%d", cfg.UsageTokenBucketSize, cfg.UsageTokenRetentionDays, cfg.UsageTokenExportMaxRows)
	}
}

// TestValidate_UsageTokenConfig pins the Validate() side: bad enum values and
// non-positive retention are rejected at boot.
func TestValidate_UsageTokenConfig(t *testing.T) {
	t.Parallel()

	t.Run("bad bucket size rejected", func(t *testing.T) {
		t.Parallel()
		cfg := validRealWeChatConfig()
		cfg.UsageTokenBucketSize = "minute"
		if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "USAGE_TOKEN_BUCKET_SIZE") {
			t.Errorf("want USAGE_TOKEN_BUCKET_SIZE rejection, got %v", err)
		}
	})
	t.Run("day accepted", func(t *testing.T) {
		t.Parallel()
		cfg := validRealWeChatConfig()
		cfg.UsageTokenBucketSize = "day"
		if err := cfg.Validate(); err != nil {
			t.Errorf("day must validate, got %v", err)
		}
	})
	t.Run("non-positive retention rejected", func(t *testing.T) {
		t.Parallel()
		cfg := validRealWeChatConfig()
		cfg.UsageTokenRetentionDays = 0
		if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "USAGE_TOKEN_RETENTION_DAYS") {
			t.Errorf("want USAGE_TOKEN_RETENTION_DAYS rejection, got %v", err)
		}
	})
	t.Run("non-positive export cap rejected", func(t *testing.T) {
		t.Parallel()
		cfg := validRealWeChatConfig()
		cfg.UsageTokenExportMaxRows = 0
		if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "USAGE_TOKEN_EXPORT_MAX_ROWS") {
			t.Errorf("want USAGE_TOKEN_EXPORT_MAX_ROWS rejection, got %v", err)
		}
	})
}
