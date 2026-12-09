package e2e

import (
	"bytes"
	"context"
	"crypto"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/jmoiron/sqlx"
	_ "github.com/lib/pq"
	"github.com/yunhou/users/internal/billing/paddle"
	"github.com/yunhou/users/internal/billing/wechat"
	"github.com/yunhou/users/internal/config"
	inferencepostgres "github.com/yunhou/users/internal/inference/postgres"
	"github.com/yunhou/users/internal/llm"
	"github.com/yunhou/users/internal/middleware"
	"github.com/yunhou/users/internal/repo"
	"github.com/yunhou/users/internal/router"
	"github.com/yunhou/users/internal/service"
	"github.com/yunhou/users/internal/util"
)

// e2eWebhookSecrets holds the in-test secrets used to sign webhook bodies.
// Defined as constants so the matching helpers (signStripe, signWeChat) can
// produce real signatures the verifier will accept.
const (
	e2eStripeSecret = "whsec_e2e_test_secret"
	e2eWeChatKey    = "01234567890123456789012345678901" // 32 bytes
	e2ePaddleSecret = "e2e-paddle-webhook-secret"
	// Alipay uses RSA2 with a real key pair; generated in setupE2EServerWithVerifier.
)

// stubRefundAPI is the e2e placeholder for the channel refund API. Returns
// a deterministic external_refund_id derived from the idempotency key so
// retries don't collide on UNIQUE(channel, external_refund_id). Real
// Stripe/WeChat/Alipay HTTP clients land in v2.
type stubRefundAPI struct{}

func (stubRefundAPI) Refund(_ context.Context, _, _, merchantRefundNo string, _ float64, idempotencyKey string) (string, error) {
	if merchantRefundNo != "" {
		return merchantRefundNo, nil
	}
	return "re_e2e_" + idempotencyKey, nil
}

const (
	defaultDBURL   = "postgres://postgres@localhost/yunhou_users?sslmode=disable"
	mockGitHubCode = "mock-github-auth-code"
	mockGitHubUID  = "999888777"
	mockGitHubUser = "e2e_test_user"
	mockGitHubMail = "e2e@test.example.com"
	mockGoogleCode = "mock-google-auth-code"
	mockGoogleSub  = "109876543210"
	mockGoogleUser = "E2E Google User"
	mockGoogleMail = "e2e-google@test.example.com"
	superAppID     = "yundian"
	// e2eAppSecret is the plaintext secret every seeded app uses. The
	// bcrypt-hashed form lives in apps.secret_hash; tests set the matching
	// X-App-Secret header via appAuthHeaders to authenticate against the
	// InternalAppAuth middleware.
	e2eAppSecret = "e2e-test-app-secret-do-not-use-in-prod"
)

func connectDB(t *testing.T) *sqlx.DB {
	t.Helper()
	dbURL := envOr("E2E_DATABASE_URL", defaultDBURL)
	db, err := sqlx.Connect("postgres", dbURL)
	if err != nil {
		t.Fatalf("connect db: %v — ensure PostgreSQL is running and yunhou_users database exists", err)
	}
	db.SetMaxOpenConns(5)
	db.SetMaxIdleConns(2)
	db.SetConnMaxLifetime(time.Minute)
	return db
}

func cleanupDB(t *testing.T, db *sqlx.DB) {
	t.Helper()
	// Inference tables first: inference_billing_accounts references users
	// without cascade (去标识化账本边界), so the legacy wipe below would
	// violate the FK if any test left inference rows behind.
	// TRUNCATE ... CASCADE sidesteps the requests/windows FK ring.
	if _, err := db.Exec(`TRUNCATE
		inference_audit_log, operator_roles,
		inference_wallet_entries, inference_wallet_audits,
		inference_wallet_holds, inference_wallets, inference_payg_config,
		inference_response_chains,
		inference_reconciliation_jobs, inference_outbox,
		inference_ledger_entries, inference_adjustments,
		inference_concurrency_leases, inference_reservations,
		inference_rate_reservations,
		inference_quota_windows, inference_usage_records,
		inference_attempts, inference_requests,
		inference_entitlements, inference_policy_versions,
		inference_price_versions,
		inference_api_keys, inference_billing_accounts,
		inference_upstream_accounts, inference_credentials,
		inference_config_revisions, inference_model_routes,
		inference_deployments, inference_providers, inference_models
		RESTART IDENTITY CASCADE`); err != nil {
		t.Fatalf("cleanup inference tables: %v", err)
	}
	// Order matters: child tables first. plan_change_log is listed
	// explicitly (spec §10.3); the plan_id FK is ON DELETE SET NULL
	// in migration 013, so plan_change_log is independent of the
	// plans delete and its order relative to "plans" does not matter.
	tables := []string{
		"plan_upgrade_rules",
		"plan_benefit_configs",
		"plan_change_log",
		"refunds",
		// llm_usage_events.app_id 引用 apps(app_id) 无级联,必须先于 apps 清
		"llm_usage_events",
		"usage_events",
		"payments",
		"webhook_events",
		"audit_log",
		"admin_idempotency_keys",
		"orders",
		"sessions",
		"subscriptions",
		"social_identities",
		"plans",
		"apps",
		"users",
	}
	for _, tbl := range tables {
		if _, err := db.Exec(fmt.Sprintf("DELETE FROM %s", tbl)); err != nil {
			t.Fatalf("cleanup %s: %v", tbl, err)
		}
	}
}

func seedTestData(t *testing.T, db *sqlx.DB) {
	t.Helper()

	plans := []struct {
		id, name, currency string
		price              float64
		days               int
		apps               string
		trialDays          int
		description        string
		isListed           bool
		acceptingNew       bool
		displayOrder       int
	}{
		{"free", "免费", "CNY", 0, 0, "{yundian}", 0, "免费版（已下线）", false, false, 0},
		{"monthly", "按月订阅", "CNY", 19.9, 30, "{yundian,yundash}", 0, "按月订阅 ¥19.9，自动续费，可随时取消", true, true, 10},
		{"monthly_usd", "Monthly PayPal Test", "USD", 29.9, 30, "{}", 0, "PayPal USD test fixture", false, true, 0},
		{"yearly_usd", "Yearly PayPal Test", "USD", 299.9, 365, "{}", 0, "PayPal USD yearly test fixture (paddle upgrade target)", false, true, 0},
		// trial mirrors migration 018 (grantable by auth on first login,
		// never purchasable, never listed). is_active is not in the
		// INSERT column list and defaults to true, matching the migration.
		{"trial", "Free Trial", "CNY", 0, 0, "{yundian,yundash}", 7, "7 天免费试用（首次登录自动发放）", false, false, 0},
	}
	for _, p := range plans {
		_, err := db.ExecContext(context.Background(), `
			INSERT INTO plans (
				id, name, price, interval_days, apps, is_listed,
				accepting_new_subscriptions, currency, trial_days,
				description, display_order
			)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
			ON CONFLICT (id) DO UPDATE SET
				name = EXCLUDED.name,
				price = EXCLUDED.price,
				interval_days = EXCLUDED.interval_days,
				apps = EXCLUDED.apps,
				is_listed = EXCLUDED.is_listed,
				accepting_new_subscriptions = EXCLUDED.accepting_new_subscriptions,
				currency = EXCLUDED.currency,
				trial_days = EXCLUDED.trial_days,
				description = EXCLUDED.description,
				display_order = EXCLUDED.display_order
		`, p.id, p.name, p.price, p.days, p.apps, p.isListed, p.acceptingNew, p.currency, p.trialDays,
			p.description, p.displayOrder)
		if err != nil {
			t.Fatalf("seed plan %s: %v", p.id, err)
		}
	}

	// Seed super app (idempotent on app_id PK). Apps carry a bcrypt-hashed
	// secret_hash so InternalAppAuth can verify X-App-Secret. The plaintext
	// (e2eAppSecret) lives at the top of this file; tests authenticate via
	// appAuthHeaders(appID). The config JSONB carries per-app OAuth
	// provider settings — we populate the WeChat OAuth block here so the
	// /auth/wechat/* e2e tests (wechat_mock_test.go) can run without
	// first having to mutate the DB. Real-mode flow uses AppID/AppSecret
	// from this config; mock mode just needs callback_urls whitelisted.
	secretHash, err := util.HashSecret(e2eAppSecret)
	if err != nil {
		t.Fatalf("hash e2e app secret: %v", err)
	}
	wechatOAuthConfig := `{
		"oauth_providers": {
			"wechat": {
				"app_id": "wxe2e0000000000",
				"app_secret": "e2e-test-app-secret-padded-to-32",
				"callback_urls": [
					"https://staging.yunhouai.com/auth/callback",
					"https://bff.example.com/auth/wechat-callback"
				]
			},
			"github": {
				"client_id": "Iv1.e2e_test_client_id",
				"client_secret": "e2e_test_client_secret_padded",
				"callback_urls": [
					"https://staging.yunhouai.com/auth/callback",
					"https://bff.example.com/auth/github-callback"
				]
			},
			"google": {
				"client_id": "1234567890-e2e.apps.googleusercontent.com",
				"client_secret": "GOCSPX-e2e_test_google_secret",
				"callback_urls": [
					"https://staging.yunhouai.com/auth/callback",
					"https://bff.example.com/auth/google-callback"
				]
			}
		}
	}`
	_, err = db.ExecContext(context.Background(), `
		INSERT INTO apps (app_id, name, is_active, secret_hash, config)
		VALUES ($1, 'E2E Test App', true, $2, $3::jsonb)
		ON CONFLICT (app_id) DO UPDATE SET
			secret_hash = EXCLUDED.secret_hash,
			config = EXCLUDED.config
	`, superAppID, secretHash, wechatOAuthConfig)
	if err != nil {
		t.Fatalf("seed super app: %v", err)
	}

	_, err = db.ExecContext(context.Background(), `
		INSERT INTO apps (app_id, name, is_active, secret_hash, config)
		VALUES ('yundash', 'E2E Paid App', true, $1, $2::jsonb)
		ON CONFLICT (app_id) DO UPDATE SET
			secret_hash = EXCLUDED.secret_hash,
			config = EXCLUDED.config
	`, secretHash, wechatOAuthConfig)
	if err != nil {
		t.Fatalf("seed paid app: %v", err)
	}
}

func setupE2EServer(t *testing.T) (*gin.Engine, *httptest.Server, *sqlx.DB) {
	t.Helper()

	// Enable the dev-only /test/login endpoint (PAYPAL_L3_E2E_MODE=1) so the
	// e2e suite can mint JWTs without going through the GitHub OAuth redirect
	// flow. The handler returns 404 unless this is set.
	if err := os.Setenv("PAYPAL_L3_E2E_MODE", "1"); err != nil {
		t.Fatalf("set PAYPAL_L3_E2E_MODE: %v", err)
	}

	db := connectDB(t)
	t.Cleanup(func() { db.Close() })
	cleanupDB(t, db)
	seedTestData(t, db)

	keyDir := t.TempDir()
	privPath := keyDir + "/private.pem"
	pubPath := keyDir + "/public.pem"
	genRSAKeys(t, privPath, pubPath)

	cfg := &config.Config{
		Port:                    "0",
		DatabaseURL:             envOr("E2E_DATABASE_URL", defaultDBURL),
		RSAPrivate:              privPath,
		RSAPublic:               pubPath,
		GitHubClientID:          "e2e-fake-client-id",
		GitHubClientSecret:      "e2e-fake-client-secret",
		JWTAccessTTL:            15 * time.Minute,
		JWTRefreshTTL:           168 * time.Hour,
		OrderExpiryDuration:     30 * time.Minute,
		SweeperInterval:         1 * time.Minute,
		OAuthStateSecret:        "e2e-test-oauth-state-secret-padded-to-32-bytes",
		InferenceRecoveryGrace:  15 * time.Minute,
		UsageTokenBucketSize:    "hour",
		UsageTokenRetentionDays: 180,
		UsageTokenExportMaxRows: 500000,
		// Non-production signal: the e2e suite arms PAYPAL_L3_E2E_MODE /
		// wechat mocks, which config.Validate refuses under a production
		// APP_ENV (default "prod").
		AppEnv: "e2e",
		// Dashboard 运营面白名单(audit I-2):dashboard 端点以 superAppID
		// (yundian)与 yundash 双 app 互证(admin_users_test.go 幂等键
		// 按 app 隔离用例)。
		DashboardAppIDs: []string{"yundian", "yundash"},
	}

	// Repos
	userRepo := repo.NewUserRepo(db)
	identityRepo := repo.NewSocialIdentityRepo(db)
	planRepo := repo.NewPlanRepo(db)
	planChangeLogRepo := repo.NewPlanChangeLogRepo(db)
	appRepo := repo.NewAppRepo(db)
	subRepo := repo.NewSubscriptionRepo(db)
	sessionRepo := repo.NewSessionRepo(db)
	orderRepo := repo.NewOrderRepo(db)
	paymentRepo := repo.NewPaymentRepo(db)
	refundRepo := repo.NewRefundRepo(db)
	webhookEventRepo := repo.NewWebhookEventRepo(db)
	auditLogRepo := repo.NewAuditLogRepo(db)

	// Services
	tokenSvc, err := service.NewTokenService(cfg, sessionRepo, subRepo)
	if err != nil {
		t.Fatalf("new token service: %v", err)
	}

	planSvc := service.NewPlanService(planRepo, appRepo, planChangeLogRepo)
	authSvc := service.NewAuthService(userRepo, identityRepo, planRepo, subRepo, sessionRepo, appRepo, tokenSvc)
	subSvc := service.NewSubscriptionService(subRepo, planSvc)

	// Payment service with stub refund API — e2e tests for /refunds land in M5.
	// wechat_pay mock client lets e2e tests create wechat_pay orders without
	// hitting api.mch.weixin.qq.com — the mock client mints a deterministic
	// code_url from out_trade_no. Without this, PaymentService.CreateOrder
	// returns ErrWechatPayNotConfigured (because no real cert + key are
	// wired) and WeChat order tests fail at the order-creation step.
	paymentSvc := service.NewPaymentService(
		db,
		orderRepo, paymentRepo, refundRepo,
		subRepo, planRepo, userRepo,
		webhookEventRepo, auditLogRepo,
		&stubRefundAPI{},
		&wechat.Client{MockMode: true},
		cfg.OrderExpiryDuration,
	)

	gin.SetMode(gin.ReleaseMode)
	engine := gin.New()
	engine.Use(gin.Recovery())
	// providerTokenSvc is wired with nil paypal fetcher; the e2e tests for
	// /provider-token in provider_token_test.go don't currently exercise the
	// paypal upstream path. Adding paypal e2e later requires wiring a stub
	// upstream.
	providerTokenSvc := service.NewProviderTokenService(appRepo, nil)
	quoteSvc := service.NewQuoteService(planRepo, appRepo)
	chatSvc := service.NewChatService(llm.LegacyCatalog(cfg.DeepSeekAPIKey, cfg.DeepSeekBaseURL, cfg.DeepSeekModel), subRepo, planRepo, repo.NewLLMUsageRepo(db)) // chat disabled in e2e helpers
	githubOAuthSvc := service.NewGitHubOAuthService(cfg.OAuthStateSecret)
	wechatOAuthSvc := service.NewWeChatOAuthService(cfg.OAuthStateSecret)
	googleOAuthSvc := service.NewGoogleOAuthService(cfg.OAuthStateSecret)
	// Cancellable context so rate-limit cleanup goroutines die at test end
	// (see setupE2EServerWithVerifier for the full rationale).
	setupCtx, cancelSetup := context.WithCancel(context.Background())
	t.Cleanup(cancelSetup)
	router.Setup(setupCtx, engine, db,
		appRepo, repo.NewAuditLogRepo(db), userRepo, identityRepo, planRepo, subRepo, sessionRepo,
		tokenSvc, authSvc, subSvc, planSvc,
		paymentSvc, &middleware.MultiChannelVerifier{}, nil,
		providerTokenSvc, quoteSvc, chatSvc, nil, githubOAuthSvc, wechatOAuthSvc, googleOAuthSvc, false, false, "e2e", service.NewUsageService(repo.NewUsageRepo(db)), service.NewUsageTokenService(repo.NewUsageTokenRepo(db), "hour", 180, 500000), nil, nil, nil, service.NewLLMUsageService(repo.NewLLMUsageRepo(db)), nil, service.NewAdminOpsService(repo.NewAdminUsersRepo(db)), service.NewAdminUsersService(repo.NewAdminUsersRepo(db)),
		cfg.DashboardAppIDs)

	return engine, nil, db
}

// setupE2EServerWithGH is the GitHub-OAuth-aware sibling of
// setupE2EServer. It returns an *E2EServer whose GitHubOAuthService
// field holds the live service so tests can call SetAccessTokenURL /
// SetAuthorizeURL / SetUserURL / SetEmailsURL to point at an
// httptest mock. The rest of the wiring is identical to setupE2EServer.
func setupE2EServerWithGH(t *testing.T) (*E2EServer, *sqlx.DB) {
	t.Helper()

	if err := os.Setenv("PAYPAL_L3_E2E_MODE", "1"); err != nil {
		t.Fatalf("set PAYPAL_L3_E2E_MODE: %v", err)
	}

	db := connectDB(t)
	t.Cleanup(func() { db.Close() })
	cleanupDB(t, db)
	seedTestData(t, db)

	keyDir := t.TempDir()
	privPath := keyDir + "/private.pem"
	pubPath := keyDir + "/public.pem"
	genRSAKeys(t, privPath, pubPath)

	cfg := &config.Config{
		Port:                    "0",
		DatabaseURL:             envOr("E2E_DATABASE_URL", defaultDBURL),
		RSAPrivate:              privPath,
		RSAPublic:               pubPath,
		GitHubClientID:          "Iv1.e2e_test_client_id",
		GitHubClientSecret:      "e2e_test_client_secret_padded",
		JWTAccessTTL:            15 * time.Minute,
		JWTRefreshTTL:           168 * time.Hour,
		OrderExpiryDuration:     30 * time.Minute,
		SweeperInterval:         1 * time.Minute,
		OAuthStateSecret:        "e2e-test-oauth-state-secret-padded-to-32-bytes",
		InferenceRecoveryGrace:  15 * time.Minute,
		UsageTokenBucketSize:    "hour",
		UsageTokenRetentionDays: 180,
		UsageTokenExportMaxRows: 500000,
		// Non-production signal: the e2e suite arms PAYPAL_L3_E2E_MODE /
		// wechat mocks, which config.Validate refuses under a production
		// APP_ENV (default "prod").
		AppEnv: "e2e",
		// Dashboard 运营面白名单(audit I-2):dashboard 端点以 superAppID
		// (yundian)与 yundash 双 app 互证(admin_users_test.go 幂等键
		// 按 app 隔离用例)。
		DashboardAppIDs: []string{"yundian", "yundash"},
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("config validate: %v", err)
	}

	userRepo := repo.NewUserRepo(db)
	identityRepo := repo.NewSocialIdentityRepo(db)
	planRepo := repo.NewPlanRepo(db)
	planChangeLogRepo := repo.NewPlanChangeLogRepo(db)
	appRepo := repo.NewAppRepo(db)
	subRepo := repo.NewSubscriptionRepo(db)
	sessionRepo := repo.NewSessionRepo(db)
	orderRepo := repo.NewOrderRepo(db)
	paymentRepo := repo.NewPaymentRepo(db)
	refundRepo := repo.NewRefundRepo(db)
	webhookEventRepo := repo.NewWebhookEventRepo(db)
	auditLogRepo := repo.NewAuditLogRepo(db)

	tokenSvc, err := service.NewTokenService(cfg, sessionRepo, subRepo)
	if err != nil {
		t.Fatalf("token svc: %v", err)
	}
	planSvc := service.NewPlanService(planRepo, appRepo, planChangeLogRepo)
	authSvc := service.NewAuthService(userRepo, identityRepo, planRepo, subRepo, sessionRepo, appRepo, tokenSvc)
	subSvc := service.NewSubscriptionService(subRepo, planSvc)
	paymentSvc := service.NewPaymentService(
		db, orderRepo, paymentRepo, refundRepo,
		subRepo, planRepo, userRepo,
		webhookEventRepo, auditLogRepo,
		&stubRefundAPI{},
		&wechat.Client{MockMode: true},
		cfg.OrderExpiryDuration,
	)

	providerTokenSvc := service.NewProviderTokenService(appRepo, nil)
	quoteSvc := service.NewQuoteService(planRepo, appRepo)
	chatSvc := service.NewChatService(llm.LegacyCatalog(cfg.DeepSeekAPIKey, cfg.DeepSeekBaseURL, cfg.DeepSeekModel), subRepo, planRepo, repo.NewLLMUsageRepo(db)) // chat disabled in e2e helpers
	githubOAuthSvc := service.NewGitHubOAuthService(cfg.OAuthStateSecret)
	wechatOAuthSvc := service.NewWeChatOAuthService(cfg.OAuthStateSecret)
	googleOAuthSvc := service.NewGoogleOAuthService(cfg.OAuthStateSecret)

	gin.SetMode(gin.ReleaseMode)
	engine := gin.New()
	engine.Use(gin.Recovery())
	setupCtx, cancelSetup := context.WithCancel(context.Background())
	t.Cleanup(cancelSetup)
	router.Setup(setupCtx, engine, db,
		appRepo, repo.NewAuditLogRepo(db), userRepo, identityRepo, planRepo, subRepo, sessionRepo,
		tokenSvc, authSvc, subSvc, planSvc,
		paymentSvc, &middleware.MultiChannelVerifier{}, nil,
		providerTokenSvc, quoteSvc, chatSvc, nil, githubOAuthSvc, wechatOAuthSvc, googleOAuthSvc, false, false, "e2e", service.NewUsageService(repo.NewUsageRepo(db)), service.NewUsageTokenService(repo.NewUsageTokenRepo(db), "hour", 180, 500000), nil, nil, nil, service.NewLLMUsageService(repo.NewLLMUsageRepo(db)), nil, service.NewAdminOpsService(repo.NewAdminUsersRepo(db)), service.NewAdminUsersService(repo.NewAdminUsersRepo(db)),
		cfg.DashboardAppIDs)

	return &E2EServer{
		Engine:             engine,
		DB:                 db,
		GitHubOAuthService: githubOAuthSvc,
		GoogleOAuthService: googleOAuthSvc,
	}, db
}

func newMockGitHubServer(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()

	mux.HandleFunc("/login/oauth/access_token", func(w http.ResponseWriter, r *http.Request) {
		if r.FormValue("code") != mockGitHubCode {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprintf(w, `{"error":"bad_verification_code"}`)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"access_token":"ghu_mock_token_12345","token_type":"bearer"}`)
	})

	mux.HandleFunc("/user", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"id":%s,"login":"%s","avatar_url":"https://avatars.test/u/%s","email":"%s"}`,
			mockGitHubUID, mockGitHubUser, mockGitHubUID, mockGitHubMail)
	})

	mux.HandleFunc("/user/emails", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `[{"email":"%s","primary":true,"verified":true}]`, mockGitHubMail)
	})

	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func newMockGoogleServer(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()

	mux.HandleFunc("/token", func(w http.ResponseWriter, r *http.Request) {
		if r.FormValue("code") != mockGoogleCode {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprintf(w, `{"error":"invalid_grant"}`)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"access_token":"ya29.mock_token_12345","token_type":"Bearer"}`)
	})

	mux.HandleFunc("/v1/userinfo", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"sub":%q,"name":%q,"email":%q,"email_verified":true,"picture":"https://lh3.googleusercontent.com/a/mock"}`,
			mockGoogleSub, mockGoogleUser, mockGoogleMail)
	})

	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func genRSAKeys(t *testing.T, privPath, pubPath string) {
	t.Helper()
	if err := exec.Command("sh", "-c",
		fmt.Sprintf("openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out %s && openssl rsa -pubout -in %s -out %s", privPath, privPath, pubPath),
	).Run(); err != nil {
		t.Fatalf("generate RSA keys: %v", err)
	}
}

// --- HTTP helpers ---

type httpResponse struct {
	StatusCode int
	Body       []byte
	Headers    http.Header
}

func doRequest(t *testing.T, engine *gin.Engine, method, path, body string, headers map[string]string) *httpResponse {
	t.Helper()
	var bodyReader io.Reader
	if body != "" {
		bodyReader = bytes.NewReader([]byte(body))
	}
	req := httptest.NewRequest(method, path, bodyReader)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	w := httptest.NewRecorder()
	engine.ServeHTTP(w, req)
	return &httpResponse{StatusCode: w.Code, Body: w.Body.Bytes(), Headers: w.Header()}
}

func (r *httpResponse) JSON(t *testing.T, v any) {
	t.Helper()
	if err := json.Unmarshal(r.Body, v); err != nil {
		t.Fatalf("parse json: %v\nbody: %s", err, string(r.Body))
	}
}

func extractQuery(t *testing.T, rawURL, key string) string {
	t.Helper()
	u, err := url.Parse(rawURL)
	if err != nil {
		t.Fatalf("parse url %q: %v", rawURL, err)
	}
	return u.Query().Get(key)
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// E2EServer is the configured engine + DB + verifier setup that payment
// and webhook tests share. setupE2EServer (no verifier) is for the auth
// tests that don't exercise webhooks.
type E2EServer struct {
	Engine *gin.Engine
	DB     *sqlx.DB
	// Verifier config so test code can sign webhooks.
	StripeSecret string
	WeChatKey    []byte
	// AlipayPublicKey is exposed so tests can verify they emit only
	// payloads whose signature the verifier would accept.
	AlipayPublicPEM []byte
	// GitHubOAuthService is exposed so the GitHub OAuth e2e test can
	// override the upstream URLs to point at the mock httptest server
	// rather than api.github.com. Production wiring leaves this nil.
	GitHubOAuthService *service.GitHubOAuthService
	GoogleOAuthService *service.GoogleOAuthService
}

// setupE2EServerWithVerifier returns a server wired with real signature
// verifiers (Stripe + WeChat + Alipay) so webhook tests can sign their own
// payloads. Alipay's key pair is generated in-memory per test. WeChat
// pay is in REAL mode — pass wechatPayMock=true via
// setupE2EServerWithMockWeChatPay to flip the mock branch on.
func setupE2EServerWithVerifier(t *testing.T) *E2EServer {
	return setupE2EServerWithVerifierOpts(t, false /* wechatPayMock */)
}

// setupE2EServerWithMockWeChatPay mirrors setupE2EServerWithVerifier but
// turns on the wechat_pay mock branch end-to-end:
//   - WeChatPayV3Verifier.MockMode = true (skip HMAC match)
//   - WebhookHandler.mockWechatPay = true (skip AES-GCM decrypt, accept plaintext)
//   - router.Setup(wechatPayMock=true)
//
// The Stripe / Alipay / PayPal verifiers stay at their default (real)
// configs so non-wechat webhook tests continue to work unmodified. The
// mock branch only affects wechat_pay.
func setupE2EServerWithMockWeChatPay(t *testing.T) *E2EServer {
	return setupE2EServerWithVerifierOpts(t, true /* wechatPayMock */)
}

// setupE2EServerWithVerifierOpts is the shared implementation behind
// setupE2EServerWithVerifier (mock off) and setupE2EServerWithMockWeChatPay
// (mock on). Passing wechatPayMock=true wires the WeChatPayV3Verifier's
// MockMode, the handler's mockWechatPay, and router.Setup's wechatPayMock
// in lockstep — there's no way to get them out of sync.
func setupE2EServerWithVerifierOpts(t *testing.T, wechatPayMock bool) *E2EServer {
	t.Helper()

	// Mirror setupE2EServer's env gate: /test/login is the path loginAndGetToken
	// uses, and without this env the handler returns 404 regardless of which
	// helper set up the server. Idempotent across calls.
	if err := os.Setenv("PAYPAL_L3_E2E_MODE", "1"); err != nil {
		t.Fatalf("set PAYPAL_L3_E2E_MODE: %v", err)
	}

	middleware.ClearPaypalVerifyCache()

	db := connectDB(t)
	t.Cleanup(func() { db.Close() })
	cleanupDB(t, db)
	seedTestData(t, db)

	keyDir := t.TempDir()
	privPath := keyDir + "/private.pem"
	pubPath := keyDir + "/public.pem"
	genRSAKeys(t, privPath, pubPath)

	cfg := &config.Config{
		Port:                    "0",
		DatabaseURL:             envOr("E2E_DATABASE_URL", defaultDBURL),
		RSAPrivate:              privPath,
		RSAPublic:               pubPath,
		GitHubClientID:          "e2e-fake-client-id",
		GitHubClientSecret:      "e2e-fake-fake-client-secret",
		JWTAccessTTL:            15 * time.Minute,
		JWTRefreshTTL:           168 * time.Hour,
		OrderExpiryDuration:     30 * time.Minute,
		SweeperInterval:         1 * time.Minute,
		OAuthStateSecret:        "e2e-test-oauth-state-secret-padded-to-32-bytes",
		InferenceRecoveryGrace:  15 * time.Minute,
		UsageTokenBucketSize:    "hour",
		UsageTokenRetentionDays: 180,
		UsageTokenExportMaxRows: 500000,
		// Non-production signal: the e2e suite arms PAYPAL_L3_E2E_MODE /
		// wechat mocks, which config.Validate refuses under a production
		// APP_ENV (default "prod").
		AppEnv: "e2e",
		// Dashboard 运营面白名单(audit I-2):dashboard 端点以 superAppID
		// (yundian)与 yundash 双 app 互证(admin_users_test.go 幂等键
		// 按 app 隔离用例)。
		DashboardAppIDs: []string{"yundian", "yundash"},
	}

	userRepo := repo.NewUserRepo(db)
	identityRepo := repo.NewSocialIdentityRepo(db)
	planRepo := repo.NewPlanRepo(db)
	planChangeLogRepo := repo.NewPlanChangeLogRepo(db)
	appRepo := repo.NewAppRepo(db)
	subRepo := repo.NewSubscriptionRepo(db)
	sessionRepo := repo.NewSessionRepo(db)
	orderRepo := repo.NewOrderRepo(db)
	paymentRepo := repo.NewPaymentRepo(db)
	refundRepo := repo.NewRefundRepo(db)
	webhookEventRepo := repo.NewWebhookEventRepo(db)
	auditLogRepo := repo.NewAuditLogRepo(db)

	tokenSvc, err := service.NewTokenService(cfg, sessionRepo, subRepo)
	if err != nil {
		t.Fatalf("new token service: %v", err)
	}
	planSvc := service.NewPlanService(planRepo, appRepo, planChangeLogRepo)
	authSvc := service.NewAuthService(userRepo, identityRepo, planRepo, subRepo, sessionRepo, appRepo, tokenSvc)
	subSvc := service.NewSubscriptionService(subRepo, planSvc)

	paymentSvc := service.NewPaymentService(
		db,
		orderRepo, paymentRepo, refundRepo,
		subRepo, planRepo, userRepo,
		webhookEventRepo, auditLogRepo,
		&stubRefundAPI{},
		&wechat.Client{MockMode: true},
		cfg.OrderExpiryDuration,
	)
	// Paddle channel: mock client (canned checkout txn + next_billed_at)
	// and a plan → price map, mirroring the production wiring in
	// cmd/server/main.go.
	paymentSvc.SetPaddleClient(&paddle.Client{MockMode: true})
	paymentSvc.SetPaddlePrices(map[string]string{
		"monthly_usd": "pri_e2e_monthly_usd",
		"yearly_usd":  "pri_e2e_yearly_usd",
	})
	// Task 10: wire the payment → entitlement loop exactly like
	// cmd/server does — coding-plan orders snapshot their benefit spec at
	// creation and the webhook/confirm paths enqueue the sync message in
	// the same transaction. Tests drive the worker pass synchronously on
	// the same DB.
	infStore := inferencepostgres.NewStore(db)
	benefitRepo := repo.NewPlanBenefitRepo(db)
	paymentSvc.SetBenefitRepo(benefitRepo)
	paymentSvc.SetBenefitSync(infStore)
	subSvc.SetBenefitSync(db, infStore)

	alipayPriv, alipayPubPEM := genAlipayRSAKeyPair(t)
	paypalVerifySrv := newMockPaypalVerifyServer(t)
	cfg.PaypalEnv = "sandbox"
	cfg.PaypalWebhookIDSandbox = "wbh_e2e_paypal"
	cfg.PaypalAPIBaseSandbox = paypalVerifySrv.URL
	cfg.PaypalWebhookIDLive = ""
	cfg.PaypalAPIBaseLive = ""
	mv := &middleware.MultiChannelVerifier{
		Stripe: &middleware.StripeVerifier{Secret: []byte(e2eStripeSecret)},
		WeChat: &middleware.WeChatPayV3Verifier{
			APIv3Key: []byte(e2eWeChatKey),
			MockMode: wechatPayMock,
			// 2026-07-23: e2e previously relied on the APIv3-key HMAC
			// scheme that real WeChat has never used. The new
			// platform-cert RSA verify needs a matching pubkey; signWeChat
			// uses the e2eWeChatPlatformKey below to produce valid
			// signatures. Only wired when wechatPayMock is off — mock
			// mode short-circuits on header presence and never reaches
			// the key lookup.
			PlatformKeys: newE2EPlatformKeySource(t),
		},
		Alipay: &middleware.AlipayVerifier{PublicKey: mustParseAlipayPubKey(t, alipayPubPEM)},
		Paddle: &middleware.PaddleVerifier{Secret: []byte(e2ePaddleSecret)},
		Paypal: &middleware.PaypalVerifier{
			HTTPClient:       &http.Client{Timeout: 2 * time.Second},
			SandboxWebhookID: cfg.PaypalWebhookIDSandbox,
			LiveWebhookID:    cfg.PaypalWebhookIDLive,
			SandboxAPIBase:   cfg.PaypalAPIBaseSandbox,
			LiveAPIBase:      cfg.PaypalAPIBaseLive,
			Env:              cfg.PaypalEnv,
		},
	}

	gin.SetMode(gin.ReleaseMode)
	engine := gin.New()
	engine.Use(gin.Recovery())
	providerTokenSvc := service.NewProviderTokenService(appRepo, nil)
	quoteSvc := service.NewQuoteService(planRepo, appRepo)
	chatSvc := service.NewChatService(llm.LegacyCatalog(cfg.DeepSeekAPIKey, cfg.DeepSeekBaseURL, cfg.DeepSeekModel), subRepo, planRepo, repo.NewLLMUsageRepo(db)) // chat disabled in e2e helpers
	githubOAuthSvc := service.NewGitHubOAuthService(cfg.OAuthStateSecret)
	wechatOAuthSvc := service.NewWeChatOAuthService(cfg.OAuthStateSecret)
	googleOAuthSvc := service.NewGoogleOAuthService(cfg.OAuthStateSecret)
	setupCtx, cancelSetup := context.WithCancel(context.Background())
	t.Cleanup(cancelSetup)
	router.Setup(setupCtx, engine, db,
		appRepo, repo.NewAuditLogRepo(db), userRepo, identityRepo, planRepo, subRepo, sessionRepo,
		tokenSvc, authSvc, subSvc, planSvc,
		paymentSvc, mv, []byte(e2eWeChatKey),
		providerTokenSvc, quoteSvc, chatSvc, nil, githubOAuthSvc, wechatOAuthSvc, googleOAuthSvc, false, wechatPayMock, "e2e", service.NewUsageService(repo.NewUsageRepo(db)), service.NewUsageTokenService(repo.NewUsageTokenRepo(db), "hour", 180, 500000), nil, nil, nil, service.NewLLMUsageService(repo.NewLLMUsageRepo(db)), nil, service.NewAdminOpsService(repo.NewAdminUsersRepo(db)), service.NewAdminUsersService(repo.NewAdminUsersRepo(db)),
		cfg.DashboardAppIDs)

	alipayPrivHolder.Store(alipayPriv)

	return &E2EServer{
		Engine:          engine,
		DB:              db,
		StripeSecret:    e2eStripeSecret,
		WeChatKey:       []byte(e2eWeChatKey),
		AlipayPublicPEM: alipayPubPEM,
	}
}

// alipayPrivHolder holds the Alipay private key across tests so signing
// helpers can produce signatures the verifier accepts. Tests don't reach
// into this directly; they call signAlipayForTest.
var alipayPrivHolder atomic.Value // *rsa.PrivateKey

func genAlipayRSAKeyPair(t *testing.T) (*rsa.PrivateKey, []byte) {
	t.Helper()
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("rsa keygen: %v", err)
	}
	der, err := x509.MarshalPKIXPublicKey(&priv.PublicKey)
	if err != nil {
		t.Fatalf("marshal pkix: %v", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})
	return priv, pemBytes
}

func mustParseAlipayPubKey(t *testing.T, pemBytes []byte) *rsa.PublicKey {
	t.Helper()
	pub, err := middleware.LoadAlipayPublicKeyFromPEM(pemBytes)
	if err != nil {
		t.Fatalf("parse alipay pub key: %v", err)
	}
	return pub
}

// loginResult is the parsed shape of POST /test/login's data envelope.
// Callers that only want a subset of fields (e.g. access token only)
// destructure or ignore the others — Go's zero-value semantics for
// missing JSON keys make this safe.
type loginResult struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	User         struct {
		ID string `json:"id"`
	} `json:"user"`
	Subscription *struct {
		PlanID    string     `json:"plan_id"`
		PlanName  string     `json:"plan_name"`
		HasAccess bool       `json:"has_access"`
		ExpiresAt *time.Time `json:"expires_at,omitempty"`
	} `json:"subscription"`
}

// loginAndGetTokens mints a JWT pair via the dev-only /test/login
// endpoint (gated by PAYPAL_L3_E2E_MODE=1, set by TestMain) and returns
// the parsed envelope. The legacy /auth/login direct-token path was
// removed by commit 5ef27ce; tests that need a JWT call this helper.
//
// `token` is reused as the email prefix (with "@e2e.test" appended) so
// tests can mint distinct users per call while keeping the call-site
// signature close to the legacy helper. Returning a single struct
// (vs separate access/refresh/full variants) collapses three
// previously-duplicated helpers (loginAndGetToken, loginAndGetRefresh,
// testLoginFull) into one — callers ignore the fields they don't need.
func loginAndGetTokens(t *testing.T, engine *gin.Engine, token, appID string) loginResult {
	t.Helper()
	body := fmt.Sprintf(`{"email":%q,"app_id":%q}`, token+"@e2e.test", appID)
	resp := doRequest(t, engine, http.MethodPost, "/test/login?plan_id=monthly", body, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("test login failed: %d %s", resp.StatusCode, string(resp.Body))
	}
	var env struct {
		Data loginResult `json:"data"`
	}
	resp.JSON(t, &env)
	return env.Data
}

func authHeader(token string) map[string]string {
	return map[string]string{"Authorization": "Bearer " + token}
}

// appAuthHeaders returns the X-App-ID + X-App-Secret pair required to pass
// InternalAppAuth on the /apps/*, /admin/*, and rotate-secret routes. The
// secret must match the bcrypt hash seeded by seedTestData.
func appAuthHeaders(appID string) map[string]string {
	return map[string]string{
		"X-App-ID":     appID,
		"X-App-Secret": e2eAppSecret,
	}
}

// appAuthHeadersWithSecret is appAuthHeaders for an app other than the
// seeded superAppID — the secret comes from the POST /admin/apps response
// (the only place a plaintext secret ever appears). Needed now that
// /apps/:id, /admin/apps/:id and provider-token routes are scoped to the
// caller's own app.
func appAuthHeadersWithSecret(appID, secret string) map[string]string {
	return map[string]string{
		"X-App-ID":     appID,
		"X-App-Secret": secret,
	}
}

// createdAppSecret extracts data.secret from a POST /admin/apps response body.
func createdAppSecret(t *testing.T, body []byte) string {
	t.Helper()
	var parsed struct {
		Data struct {
			Secret string `json:"secret"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		t.Fatalf("decode create-app response: %v (body: %s)", err, string(body))
	}
	if parsed.Data.Secret == "" {
		t.Fatalf("create-app response missing data.secret (body: %s)", string(body))
	}
	return parsed.Data.Secret
}

// --- Webhook signing helpers (Stripe / WeChat / Alipay / LemonSqueezy) ---

// signStripe produces a Stripe-Signature header for body at unix ts.
func signStripe(secret string, ts int64, body []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(fmt.Sprintf("%d.", ts)))
	mac.Write(body)
	return fmt.Sprintf("t=%d,v1=%s", ts, hex.EncodeToString(mac.Sum(nil)))
}

// signLS removed — LemonSqueezy channel was deleted in commit d8f333d
// and the helper is no longer used. (signStripe / signAlipay / signWeChat
// below remain active.)

// signWeChat produces the four headers WeChat sends, given the body.
// 2026-07-23: real WeChat v3 webhooks are RSA-signed with the platform
// private key (signed-string "<ts>\n<nonce>\n<body>\n"); the APIv3 key
// is for AES-GCM resource decryption only. Tests now sign with the
// key wired into wechatPlatformPrivHolder (set by the e2e setup).
// The `key` arg is kept for back-compat with existing callers but
// ignored — pass any non-empty byte slice to satisfy the signature.
func signWeChat(_ []byte, ts int64, nonce, body string) (timestamp, nonceStr, signature string) {
	tsStr := fmt.Sprintf("%d", ts)
	privAny := wechatPlatformPrivHolder.Load()
	if privAny == nil {
		// Test forgot to set up the verifier — fall back to legacy HMAC
		// so the failure surfaces as a verifier-side mismatch, not a
		// nil deref panic.
		return tsStr, nonce, ""
	}
	priv := privAny.(*rsa.PrivateKey)
	hashed := sha256.Sum256([]byte(tsStr + "\n" + nonce + "\n" + body + "\n"))
	sig, err := rsa.SignPKCS1v15(rand.Reader, priv, crypto.SHA256, hashed[:])
	if err != nil {
		return tsStr, nonce, ""
	}
	return tsStr, nonce, base64.StdEncoding.EncodeToString(sig)
}

// newE2EPlatformKeySource returns a PlatformKeySource that resolves any
// serial to the test WeChat platform public key. Generated once per
// setup; concurrent-safe.
var wechatPlatformPrivHolder atomic.Value // *rsa.PrivateKey
var wechatPlatformPub atomic.Value        // *rsa.PublicKey

func newE2EPlatformKeySource(t *testing.T) *e2ePlatformKeySource {
	t.Helper()
	// sync.Once ensures the first concurrent setupE2EServerWithVerifier
	// call generates one keypair; without it two goroutines could each
	// see Load()==nil, generate their own keypair, and last-write-wins
	// on Store — leaving the verifier using pubB while later signWeChat
	// calls still hold privA from the earlier Store.
	newWechatPlatformKeypairOnce.Do(initWechatPlatformKeypair)
	return &e2ePlatformKeySource{}
}

var newWechatPlatformKeypairOnce sync.Once

func initWechatPlatformKeypair() {
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		panic("e2e: rsa.GenerateKey for wechat platform: " + err.Error())
	}
	wechatPlatformPrivHolder.Store(priv)
	wechatPlatformPub.Store(&priv.PublicKey)
}

type e2ePlatformKeySource struct{}

func (e2ePlatformKeySource) PublicKeyFor(_ context.Context, _ string) (*rsa.PublicKey, error) {
	v := wechatPlatformPub.Load()
	if v == nil {
		return nil, errors.New("e2e platform key not initialised")
	}
	return v.(*rsa.PublicKey), nil
}

// signAlipay produces a complete signed form-encoded body ready to POST
// to /webhooks/payment/alipay. The params map must NOT include `sign` or
// `sign_type`; those are added by this helper.
func signAlipay(t *testing.T, params map[string]string) string {
	t.Helper()
	privAny := alipayPrivHolder.Load()
	if privAny == nil {
		t.Fatal("alipayPrivHolder not initialized — call setupE2EServerWithVerifier first")
	}
	priv := privAny.(*rsa.PrivateKey)

	// Build canonical string per Alipay's official async-notify spec:
	// exclude sign/sign_type, sort keys, join key=value with the DECODED
	// (plaintext) values. params is already plaintext, matching what
	// url.ParseQuery yields on the verifier side.
	keys := make([]string, 0, len(params))
	for k := range params {
		if k == "sign" || k == "sign_type" {
			continue
		}
		keys = append(keys, k)
	}
	sortStrings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, k+"="+params[k])
	}
	canonical := strings.Join(parts, "&")

	hashed := sha256.Sum256([]byte(canonical))
	sig, err := rsa.SignPKCS1v15(rand.Reader, priv, crypto.SHA256, hashed[:])
	if err != nil {
		t.Fatalf("alipay sign: %v", err)
	}
	sigB64 := base64.StdEncoding.EncodeToString(sig)

	// Build the full body with sign + sign_type appended (URL-encoded so
	// url.ParseQuery on the receiving side correctly decodes them).
	allParams := make(map[string]string, len(params)+2)
	for k, v := range params {
		allParams[k] = v
	}
	allParams["sign"] = sigB64
	allParams["sign_type"] = "RSA2"

	// Render in original-key order is irrelevant for verification — the
	// verifier re-sorts. We render in insertion order for readability.
	bodyKeys := make([]string, 0, len(allParams))
	for k := range params {
		bodyKeys = append(bodyKeys, k)
	}
	bodyKeys = append(bodyKeys, "sign", "sign_type")
	out := make([]string, 0, len(allParams))
	for _, k := range bodyKeys {
		out = append(out, alipayURLEncodeForTest(k)+"="+alipayURLEncodeForTest(allParams[k]))
	}
	return strings.Join(out, "&")
}

// sortStrings sorts a string slice in place.
func sortStrings(s []string) {
	sort.Strings(s)
}

// alipayURLEncodeForTest percent-encodes every non-alphanumeric byte. It is
// used ONLY to render the form-encoded POST body (any valid form encoding
// works — the verifier runs url.ParseQuery); it no longer participates in
// the signed canonical string, which Alipay defines over decoded values.
func alipayURLEncodeForTest(s string) string {
	const hexChars = "0123456789ABCDEF"
	var sb strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'):
			sb.WriteByte(c)
		default:
			sb.WriteByte('%')
			sb.WriteByte(hexChars[c>>4])
			sb.WriteByte(hexChars[c&0xF])
		}
	}
	return sb.String()
}
func encryptForWeChat(t *testing.T, key []byte, plaintext []byte) (ciphertextB64, nonceStr, aad string) {
	t.Helper()
	nonce := "n12byte_test" // GCM requires exactly 12 bytes
	aadStr := "transaction_event"

	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes cipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("gcm: %v", err)
	}
	ciphertext := gcm.Seal(nil, []byte(nonce), plaintext, []byte(aadStr))
	return base64.StdEncoding.EncodeToString(ciphertext), nonce, aadStr
}

// ============================================================================
// PayPal webhook harness
// ============================================================================

// newMockPaypalVerifyServer spins up a local httptest server that mimics
// PayPal's verify-webhook-signature endpoint. We can't unit-test against
// PayPal's real API; the verifier only cares that the response payload
// parses as JSON with verification_status=SUCCESS, so a stub is enough.
func newMockPaypalVerifyServer(t *testing.T) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		t.Logf("mock-paypal-verify hit: %s %s body=%d bytes", r.Method, r.URL.Path, len(body))
		// Drain body so the request is fully consumed before returning —
		// matches PayPal's behavior and lets httptest close cleanly.
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, `{"verification_status":"SUCCESS"}`)
	}))
	t.Cleanup(srv.Close)
	return srv
}

// paypalHeaders builds the 5 signature headers PayPal would have sent.
// The verifier only checks for non-empty values; actual signature
// validation is delegated to PayPal's verify endpoint (mocked above).
func paypalHeaders(transmissionID, sigStub string) map[string]string {
	return map[string]string{
		"PAYPAL-AUTH-ALGO":         "SHA256withRSA",
		"PAYPAL-CERT-URL":          "https://api.sandbox.paypal.com/v1/notifications/certs/CERT-test",
		"PAYPAL-TRANSMISSION-ID":   transmissionID,
		"PAYPAL-TRANSMISSION-SIG":  sigStub,
		"PAYPAL-TRANSMISSION-TIME": time.Now().UTC().Format(time.RFC3339),
	}
}

// paypalCaptureCompletedBody builds a typical PAYMENT.CAPTURE.COMPLETED
// JSON body for a one-time capture.
func paypalCaptureCompletedBody(eventID, captureID, customID string, amount string) []byte {
	return []byte(fmt.Sprintf(`{
		"id": %q,
		"event_type": "PAYMENT.CAPTURE.COMPLETED",
		"resource": {
			"id": %q,
			"custom_id": %q,
			"amount": {"value": %q, "currency_code": "USD"}
		}
	}`, eventID, captureID, customID, amount))
}

// paypalSaleCompletedBody builds a PAYMENT.SALE.COMPLETED renewal body.
// Amount must match the seeded monthly_usd plan price (29.90 USD): the
// 2026-10 hardening hard-rejects renewals below plan price when
// PLAN_AMOUNT_OVERRIDE_JSON is not active.
func paypalSaleCompletedBody(eventID, saleID, billingAgreementID, customID, nextBillingTime string) []byte {
	return []byte(fmt.Sprintf(`{
		"id": %q,
		"event_type": "PAYMENT.SALE.COMPLETED",
		"resource": {
			"id": %q,
			"billing_agreement_id": %q,
			"custom_id": %q,
			"amount": {"value": "29.90", "currency_code": "USD"},
			"billing_info": {"next_billing_time": %q}
		}
	}`, eventID, saleID, billingAgreementID, customID, nextBillingTime))
}

// paddleSignatureHeaders builds a real Paddle-Signature header
// (ts=<unix>;h1=HMAC-SHA256(secret, "ts:"+body)) so the e2e suite drives
// the paddle channel through the production verifier.
func paddleSignatureHeaders(secret string, body []byte) map[string]string {
	ts := time.Now().Unix()
	mac := hmac.New(sha256.New, []byte(secret))
	fmt.Fprintf(mac, "%d:%s", ts, body)
	return map[string]string{
		"Paddle-Signature": fmt.Sprintf("ts=%d;h1=%x", ts, mac.Sum(nil)),
	}
}
