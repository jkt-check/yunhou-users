package handler

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/service"
	"github.com/yunhou/users/internal/util"
)

const googleTestSecret = "test-google-handler-oauth-secret-pad"

type googleStubAuthSvc struct {
	loginResp *service.LoginResponse
	loginErr  error
	calls     int
	lastReq   service.LoginWithProfileRequest
}

func (s *googleStubAuthSvc) LoginWithProfile(_ context.Context, req service.LoginWithProfileRequest) (*service.LoginResponse, error) {
	s.calls++
	s.lastReq = req
	if s.loginErr != nil {
		return nil, s.loginErr
	}
	return s.loginResp, nil
}
func (s *googleStubAuthSvc) Logout(_ context.Context, _ string) error { return nil }
func (s *googleStubAuthSvc) RefreshToken(_ context.Context, _, _ string) (*service.LoginResponse, error) {
	return nil, nil
}
func (s *googleStubAuthSvc) TestLogin(_ context.Context, _ service.TestLoginRequest) (*service.LoginResponse, error) {
	return nil, nil
}

func googleAppWithOAuth(callbackURLs ...string) *model.App {
	cfg := model.AppConfig{
		OAuthProviders: &model.OAuthProvidersConfig{
			Google: &model.GoogleOAuthConfig{
				ClientID:     "123.apps.googleusercontent.com",
				ClientSecret: "GOCSPX-handler-secret",
				CallbackURLs: callbackURLs,
			},
		},
	}
	raw, _ := json.Marshal(cfg)
	return &model.App{AppID: "yundian", Name: "Yundian", Config: raw, IsActive: true}
}

func installGoogleFixedClock(t *testing.T, now time.Time) {
	t.Helper()
	prev := googleOAuthClock
	googleOAuthClock = func() time.Time { return now }
	t.Cleanup(func() { googleOAuthClock = prev })
}

func googleCallbackStateFor(t *testing.T, svc *service.GoogleOAuthService, appID string, callbackIdx int, cbURLs []string, now time.Time) string {
	t.Helper()
	installGoogleFixedClock(t, now)
	cfg := &model.GoogleOAuthConfig{
		ClientID:     "123.apps.googleusercontent.com",
		ClientSecret: "GOCSPX-handler-secret",
		CallbackURLs: cbURLs,
	}
	u, err := svc.BuildAuthorizeURL(appID, cfg, callbackIdx, now)
	if err != nil {
		t.Fatalf("issue google state: %v", err)
	}
	return extractStateFromURL(t, u)
}

// =========================================================================
// /auth/google/redirect tests
// =========================================================================

func TestGoogleOAuth_Redirect_HappyPath(t *testing.T) {
	gin.SetMode(gin.TestMode)
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	appRepo := &stubAppLoader{app: googleAppWithOAuth("https://yundian.com/auth/google/callback")}
	svc := service.NewGoogleOAuthService(googleTestSecret)
	engine := gin.New()
	RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, appRepo, &googleStubAuthSvc{})

	req := httptest.NewRequest(http.MethodGet,
		"/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fyundian.com%2Fauth%2Fgoogle%2Fcallback", nil)
	w := httptest.NewRecorder()
	engine.ServeHTTP(w, req)

	if w.Code != http.StatusFound {
		t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
	}
	loc := w.Header().Get("Location")
	parsed, err := url.Parse(loc)
	if err != nil {
		t.Fatalf("parse Location: %v", err)
	}
	if parsed.Host != "accounts.google.com" || parsed.Path != "/o/oauth2/v2/auth" {
		t.Errorf("unexpected Location base: %s", loc)
	}
	q := parsed.Query()
	if q.Get("client_id") != "123.apps.googleusercontent.com" ||
		q.Get("response_type") != "code" ||
		q.Get("scope") != "openid email profile" ||
		q.Get("prompt") != "select_account" ||
		q.Get("state") == "" {
		t.Errorf("unexpected query params: %v", q)
	}
}

func TestGoogleOAuth_Redirect_PercentEncodedWhitelistMatch(t *testing.T) {
	gin.SetMode(gin.TestMode)
	appRepo := &stubAppLoader{app: googleAppWithOAuth("https://yundian.com/auth%2Fgoogle%2Fcallback")}
	svc := service.NewGoogleOAuthService(googleTestSecret)
	engine := gin.New()
	RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, appRepo, &googleStubAuthSvc{})

	req := httptest.NewRequest(http.MethodGet,
		"/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fyundian.com%2Fauth%2Fgoogle%2Fcallback", nil)
	w := httptest.NewRecorder()
	engine.ServeHTTP(w, req)

	if w.Code != http.StatusFound {
		t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
	}
}

func TestGoogleOAuth_Redirect_Errors(t *testing.T) {
	gin.SetMode(gin.TestMode)

	cases := []struct {
		name     string
		appRepo  appLoader
		url      string
		wantCode int
	}{
		{
			name:     "missing app_id",
			appRepo:  &stubAppLoader{},
			url:      "/auth/google/redirect?redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusBadRequest,
		},
		{
			name:     "missing redirect_uri",
			appRepo:  &stubAppLoader{},
			url:      "/auth/google/redirect?app_id=yundian",
			wantCode: http.StatusBadRequest,
		},
		{
			name:     "app not found",
			appRepo:  &stubAppLoader{err: errors.New("sql: no rows")},
			url:      "/auth/google/redirect?app_id=missing&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusNotFound,
		},
		{
			name:     "app loader returns nil app without error",
			appRepo:  &stubAppLoader{app: nil, err: nil},
			url:      "/auth/google/redirect?app_id=missing&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusNotFound,
		},
		{
			name: "incomplete google config (missing client_secret) returns 404",
			appRepo: &stubAppLoader{app: &model.App{
				AppID:    "yundian",
				IsActive: true,
				Config:   json.RawMessage(`{"oauth_providers":{"google":{"client_id":"cid","callback_urls":["https://x.example/cb"]}}}`),
			}},
			url:      "/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusNotFound,
		},
		{
			name: "inactive app returns 404 anti-enumeration",
			appRepo: &stubAppLoader{app: func() *model.App {
				a := googleAppWithOAuth("https://x.example/cb")
				a.IsActive = false
				return a
			}()},
			url:      "/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusNotFound,
		},
		{
			name:     "google not configured",
			appRepo:  &stubAppLoader{app: &model.App{AppID: "yundian", IsActive: true, Config: json.RawMessage(`{}`)}},
			url:      "/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusNotFound,
		},
		{
			name:     "callback_uri mismatch",
			appRepo:  &stubAppLoader{app: googleAppWithOAuth("https://yundian.com/auth/google/callback")},
			url:      "/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fevil.com%2Fcb",
			wantCode: http.StatusBadRequest,
		},
		{
			name:     "malformed app config",
			appRepo:  &stubAppLoader{app: &model.App{AppID: "yundian", IsActive: true, Config: json.RawMessage(`{broken`)}},
			url:      "/auth/google/redirect?app_id=yundian&redirect_uri=https%3A%2F%2Fx.example%2Fcb",
			wantCode: http.StatusInternalServerError,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			svc := service.NewGoogleOAuthService(googleTestSecret)
			engine := gin.New()
			RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, tc.appRepo, &googleStubAuthSvc{})

			req := httptest.NewRequest(http.MethodGet, tc.url, nil)
			w := httptest.NewRecorder()
			engine.ServeHTTP(w, req)

			if w.Code != tc.wantCode {
				t.Errorf("status = %d, want %d; body = %s", w.Code, tc.wantCode, w.Body.String())
			}
		})
	}
}

// =========================================================================
// /auth/google/callback tests
// =========================================================================

func TestGoogleOAuth_Callback_HappyPath(t *testing.T) {
	gin.SetMode(gin.TestMode)
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/token":
			w.Write([]byte(`{"access_token":"ya29.cb","token_type":"Bearer"}`))
		case "/userinfo":
			w.Write([]byte(`{"sub":"100200300","name":"Alice","email":"Alice@Example.com","email_verified":true,"picture":"https://lh3.googleusercontent.com/a/1"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()

	cbURL := "https://yundian.com/auth/google/callback"
	appRepo := &stubAppLoader{app: googleAppWithOAuth(cbURL)}
	authSvc := &googleStubAuthSvc{
		loginResp: &service.LoginResponse{
			AccessToken:  "yunhou-access",
			RefreshToken: "yunhou-refresh",
			User:         service.UserInfo{ID: "user-uuid"},
			Subscription: &service.SubscriptionInfo{PlanID: "trial", HasAccess: true},
		},
	}
	svc := service.NewGoogleOAuthService(googleTestSecret)
	svc.SetAccessTokenURL(upstream.URL + "/token")
	svc.SetUserInfoURL(upstream.URL + "/userinfo")

	engine := gin.New()
	RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, appRepo, authSvc)

	now := time.Now()
	state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, now)
	req := httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=auth-code&state="+state, nil)
	w := httptest.NewRecorder()
	engine.ServeHTTP(w, req)

	if w.Code != http.StatusFound {
		t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
	}
	loc := w.Header().Get("Location")
	if !strings.HasPrefix(loc, cbURL+"#") {
		t.Fatalf("Location = %q, want prefix %s#", loc, cbURL)
	}
	parsed, _ := url.Parse(loc)
	frag, _ := url.ParseQuery(parsed.Fragment)
	if frag.Get("token") != "yunhou-access" || frag.Get("refresh_token") != "yunhou-refresh" ||
		frag.Get("user_id") != "user-uuid" || frag.Get("has_access") != "true" {
		t.Errorf("unexpected fragment: %v", frag)
	}
	if authSvc.calls != 1 || authSvc.lastReq.Profile == nil {
		t.Fatalf("expected 1 LoginWithProfile call, got %d", authSvc.calls)
	}
	p := authSvc.lastReq.Profile
	if p.Provider != "google" || p.ProviderUID != "google_100200300" || p.Email != "alice@example.com" {
		t.Errorf("unexpected profile passed to LoginWithProfile: %+v", p)
	}
}

func TestGoogleOAuth_Callback_ErrorQueryParam(t *testing.T) {
	gin.SetMode(gin.TestMode)
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	t.Run("verified state redirects error to BFF fragment", func(t *testing.T) {
		cbURL := "https://yundian.com/auth/google/callback"
		appRepo := &stubAppLoader{app: googleAppWithOAuth(cbURL)}
		svc := service.NewGoogleOAuthService(googleTestSecret)
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, appRepo, &googleStubAuthSvc{})

		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
		req := httptest.NewRequest(http.MethodGet,
			"/auth/google/callback?error=access_denied&error_description=user+cancelled&state="+state+"&app_id=yundian", nil)
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, req)

		if w.Code != http.StatusFound {
			t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
		}
		parsed, _ := url.Parse(w.Header().Get("Location"))
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Get("error") != "access_denied" || frag.Get("error_description") != "user cancelled" {
			t.Errorf("unexpected error fragment: %v", frag)
		}
	})

	t.Run("unverifiable state returns fixed 400 JSON without reflecting untrusted query", func(t *testing.T) {
		svc := service.NewGoogleOAuthService(googleTestSecret)
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{}, &googleStubAuthSvc{})

		req := httptest.NewRequest(http.MethodGet,
			"/auth/google/callback?error=evil_injected_text&error_description=bad_desc&state=invalid", nil)
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, req)

		if w.Code != http.StatusBadRequest {
			t.Fatalf("status = %d, want 400", w.Code)
		}
		body := w.Body.String()
		if strings.Contains(body, "evil_injected_text") || strings.Contains(body, "bad_desc") {
			t.Errorf("response reflected untrusted query params: %s", body)
		}
		if !strings.Contains(body, "authorization failed") {
			t.Errorf("expected fixed message, got: %s", body)
		}
	})
}

func TestGoogleOAuth_Callback_ValidationAndConfigErrors(t *testing.T) {
	gin.SetMode(gin.TestMode)
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	t.Run("missing params or invalid state", func(t *testing.T) {
		svc := service.NewGoogleOAuthService(googleTestSecret)
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{}, &googleStubAuthSvc{})

		for _, u := range []string{
			"/auth/google/callback?code=c&state=s",
			"/auth/google/callback?app_id=yundian&state=s",
			"/auth/google/callback?app_id=yundian&code=c",
			"/auth/google/callback?app_id=yundian&code=c&state=not-valid",
		} {
			req := httptest.NewRequest(http.MethodGet, u, nil)
			w := httptest.NewRecorder()
			engine.ServeHTTP(w, req)
			if w.Code != http.StatusBadRequest {
				t.Errorf("%s: status = %d, want 400", u, w.Code)
			}
		}
	})

	t.Run("expired and replayed state", func(t *testing.T) {
		svc := service.NewGoogleOAuthService(googleTestSecret)
		cbURL := "https://yundian.com/auth/google/callback"
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth(cbURL)}, &googleStubAuthSvc{})

		now := time.Now()
		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, now)
		// Move clock past 5m TTL
		installGoogleFixedClock(t, now.Add(10*time.Minute))
		req := httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil)
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, req)
		if w.Code != http.StatusBadRequest {
			t.Errorf("expired state status = %d, want 400", w.Code)
		}

		// Replay: first verify consumes nonce, second fails
		state2 := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, now)
		if _, err := svc.VerifyCallbackState(state2, "yundian", now); err != nil {
			t.Fatalf("first verify: %v", err)
		}
		req2 := httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state2, nil)
		w2 := httptest.NewRecorder()
		engine.ServeHTTP(w2, req2)
		if w2.Code != http.StatusBadRequest {
			t.Errorf("replayed state status = %d, want 400", w2.Code)
		}
	})

	t.Run("app not found, google not configured, malformed config, out of bounds index", func(t *testing.T) {
		now := time.Now()
		svc := service.NewGoogleOAuthService(googleTestSecret)

		// App not found
		s1 := googleCallbackStateFor(t, svc, "yundian", 0, []string{"https://a"}, now)
		eng1 := gin.New()
		RegisterGoogleOAuthRoutes(eng1.Group("/auth/google"), svc, &stubAppLoader{err: errors.New("no rows")}, &googleStubAuthSvc{})
		w1 := httptest.NewRecorder()
		eng1.ServeHTTP(w1, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s1, nil))
		if w1.Code != http.StatusNotFound {
			t.Errorf("app not found status = %d, want 404", w1.Code)
		}

		// Google not configured
		s2 := googleCallbackStateFor(t, svc, "yundian", 0, []string{"https://a"}, now)
		eng2 := gin.New()
		RegisterGoogleOAuthRoutes(eng2.Group("/auth/google"), svc, &stubAppLoader{app: &model.App{AppID: "yundian", IsActive: true, Config: json.RawMessage(`{}`)}}, &googleStubAuthSvc{})
		w2 := httptest.NewRecorder()
		eng2.ServeHTTP(w2, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s2, nil))
		if w2.Code != http.StatusNotFound {
			t.Errorf("not configured status = %d, want 404", w2.Code)
		}

		// Malformed config
		s3 := googleCallbackStateFor(t, svc, "yundian", 0, []string{"https://a"}, now)
		eng3 := gin.New()
		RegisterGoogleOAuthRoutes(eng3.Group("/auth/google"), svc, &stubAppLoader{app: &model.App{AppID: "yundian", IsActive: true, Config: json.RawMessage(`{bad`)}}, &googleStubAuthSvc{})
		w3 := httptest.NewRecorder()
		eng3.ServeHTTP(w3, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s3, nil))
		if w3.Code != http.StatusInternalServerError {
			t.Errorf("malformed config status = %d, want 500", w3.Code)
		}

		// Out of bounds index (state issued with idx=1, app now only has 1 callback)
		s4 := googleCallbackStateFor(t, svc, "yundian", 1, []string{"https://a", "https://b"}, now)
		eng4 := gin.New()
		RegisterGoogleOAuthRoutes(eng4.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth("https://a")}, &googleStubAuthSvc{})
		w4 := httptest.NewRecorder()
		eng4.ServeHTTP(w4, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s4, nil))
		if w4.Code != http.StatusBadRequest {
			t.Errorf("out-of-bounds index status = %d, want 400", w4.Code)
		}

		// App loader returns (nil, nil) -> 404 without panic
		s5 := googleCallbackStateFor(t, svc, "yundian", 0, []string{"https://a"}, now)
		eng5 := gin.New()
		RegisterGoogleOAuthRoutes(eng5.Group("/auth/google"), svc, &stubAppLoader{app: nil, err: nil}, &googleStubAuthSvc{})
		w5 := httptest.NewRecorder()
		eng5.ServeHTTP(w5, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s5, nil))
		if w5.Code != http.StatusNotFound {
			t.Errorf("nil app without err status = %d, want 404", w5.Code)
		}

		// Incomplete google config (missing client_secret) -> 404
		s6 := googleCallbackStateFor(t, svc, "yundian", 0, []string{"https://a"}, now)
		eng6 := gin.New()
		incompleteApp := &model.App{
			AppID:    "yundian",
			IsActive: true,
			Config:   json.RawMessage(`{"oauth_providers":{"google":{"client_id":"cid","callback_urls":["https://a"]}}}`),
		}
		RegisterGoogleOAuthRoutes(eng6.Group("/auth/google"), svc, &stubAppLoader{app: incompleteApp}, &googleStubAuthSvc{})
		w6 := httptest.NewRecorder()
		eng6.ServeHTTP(w6, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+s6, nil))
		if w6.Code != http.StatusNotFound {
			t.Errorf("incomplete config status = %d, want 404", w6.Code)
		}
	})
}

func TestGoogleOAuth_Callback_UpstreamAndAuthErrors(t *testing.T) {
	gin.SetMode(gin.TestMode)
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	cbURL := "https://yundian.com/auth/google/callback"

	t.Run("ExchangeCode upstream error redirects with reason=google_upstream", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusBadRequest)
			w.Write([]byte(`{"error":"invalid_grant"}`))
		}))
		defer upstream.Close()

		svc := service.NewGoogleOAuthService(googleTestSecret)
		svc.SetAccessTokenURL(upstream.URL)
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth(cbURL)}, &googleStubAuthSvc{})

		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil))

		if w.Code != http.StatusFound {
			t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
		}
		parsed, _ := url.Parse(w.Header().Get("Location"))
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Get("error") != "auth_failed" || frag.Get("reason") != "google_upstream" {
			t.Errorf("fragment = %v, want error=auth_failed&reason=google_upstream", frag)
		}
	})

	t.Run("FetchGoogleProfile upstream error redirects with reason=google_upstream", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/token" {
				w.Write([]byte(`{"access_token":"tok"}`))
				return
			}
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer upstream.Close()

		svc := service.NewGoogleOAuthService(googleTestSecret)
		svc.SetAccessTokenURL(upstream.URL + "/token")
		svc.SetUserInfoURL(upstream.URL + "/userinfo")
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth(cbURL)}, &googleStubAuthSvc{})

		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil))

		if w.Code != http.StatusFound {
			t.Fatalf("status = %d, want 302", w.Code)
		}
		parsed, _ := url.Parse(w.Header().Get("Location"))
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Get("error") != "auth_failed" || frag.Get("reason") != "google_upstream" {
			t.Errorf("fragment = %v, want error=auth_failed&reason=google_upstream", frag)
		}
	})

	t.Run("expected AuthService errors redirect with mapped reason", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/token" {
				w.Write([]byte(`{"access_token":"tok"}`))
				return
			}
			w.Write([]byte(`{"sub":"123","email":"a@b.com","email_verified":true}`))
		}))
		defer upstream.Close()

		for _, tc := range []struct {
			err        error
			wantReason string
		}{
			{service.ErrUserSuspended, "user_suspended"},
			{service.ErrAppInactive, "app_disabled"},
		} {
			svc := service.NewGoogleOAuthService(googleTestSecret)
			svc.SetAccessTokenURL(upstream.URL + "/token")
			svc.SetUserInfoURL(upstream.URL + "/userinfo")
			engine := gin.New()
			RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth(cbURL)}, &googleStubAuthSvc{loginErr: tc.err})

			state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
			w := httptest.NewRecorder()
			engine.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil))

			if w.Code != http.StatusFound {
				t.Fatalf("%v: status = %d, want 302", tc.err, w.Code)
			}
			parsed, _ := url.Parse(w.Header().Get("Location"))
			frag, _ := url.ParseQuery(parsed.Fragment)
			if frag.Get("error") != "auth_failed" || frag.Get("reason") != tc.wantReason {
				t.Errorf("%v: fragment = %v, want reason=%s", tc.err, frag, tc.wantReason)
			}
		}
	})

	t.Run("unexpected AuthService error returns 500 JSON", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/token" {
				w.Write([]byte(`{"access_token":"tok"}`))
				return
			}
			w.Write([]byte(`{"sub":"123","email":"a@b.com","email_verified":true}`))
		}))
		defer upstream.Close()

		svc := service.NewGoogleOAuthService(googleTestSecret)
		svc.SetAccessTokenURL(upstream.URL + "/token")
		svc.SetUserInfoURL(upstream.URL + "/userinfo")
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: googleAppWithOAuth(cbURL)}, &googleStubAuthSvc{loginErr: errors.New("db down")})

		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil))

		if w.Code != http.StatusInternalServerError {
			t.Errorf("status = %d, want 500", w.Code)
		}
	})

	t.Run("inactive app redirects with reason=app_disabled before calling Google upstream", func(t *testing.T) {
		upstreamCalls := 0
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			upstreamCalls++
			w.WriteHeader(http.StatusOK)
		}))
		defer upstream.Close()

		inactiveApp := googleAppWithOAuth(cbURL)
		inactiveApp.IsActive = false

		svc := service.NewGoogleOAuthService(googleTestSecret)
		svc.SetAccessTokenURL(upstream.URL + "/token")
		svc.SetUserInfoURL(upstream.URL + "/userinfo")
		engine := gin.New()
		RegisterGoogleOAuthRoutes(engine.Group("/auth/google"), svc, &stubAppLoader{app: inactiveApp}, &googleStubAuthSvc{})

		state := googleCallbackStateFor(t, svc, "yundian", 0, []string{cbURL}, time.Now())
		w := httptest.NewRecorder()
		engine.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/auth/google/callback?app_id=yundian&code=c&state="+state, nil))

		if w.Code != http.StatusFound {
			t.Fatalf("status = %d, want 302; body = %s", w.Code, w.Body.String())
		}
		if upstreamCalls != 0 {
			t.Errorf("expected 0 upstream calls for inactive app, got %d", upstreamCalls)
		}
		parsed, _ := url.Parse(w.Header().Get("Location"))
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Get("error") != "auth_failed" || frag.Get("reason") != "app_disabled" {
			t.Errorf("fragment = %v, want error=auth_failed&reason=app_disabled", frag)
		}
	})
}

func TestValidateGoogleOAuthConfig(t *testing.T) {
	t.Run("happy path and multiple URLs", func(t *testing.T) {
		g := &model.GoogleOAuthConfig{
			ClientID:     "123.apps.googleusercontent.com",
			ClientSecret: "GOCSPX-secret",
			CallbackURLs: []string{
				"https://app.example.com/auth/google/callback",
				"http://localhost:3000/auth/google/callback",
				"http://127.0.0.1:8080/auth/google/callback",
			},
		}
		if err := validateGoogleOAuthConfig(g); err != nil {
			t.Errorf("unexpected error: %v", err)
		}
	})

	invalid := []struct {
		name string
		cfg  *model.GoogleOAuthConfig
	}{
		{"missing client_id", &model.GoogleOAuthConfig{ClientSecret: "s", CallbackURLs: []string{"https://x"}}},
		{"missing client_secret", &model.GoogleOAuthConfig{ClientID: "c", CallbackURLs: []string{"https://x"}}},
		{"empty callback_urls", &model.GoogleOAuthConfig{ClientID: "c", ClientSecret: "s"}},
		{"empty url entry", &model.GoogleOAuthConfig{ClientID: "c", ClientSecret: "s", CallbackURLs: []string{""}}},
		{"insecure non-loopback http", &model.GoogleOAuthConfig{ClientID: "c", ClientSecret: "s", CallbackURLs: []string{"http://example.com/cb"}}},
		{"duplicate url", &model.GoogleOAuthConfig{ClientID: "c", ClientSecret: "s", CallbackURLs: []string{"https://x/cb", "https://x/cb"}}},
	}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			if err := validateGoogleOAuthConfig(tc.cfg); err == nil {
				t.Errorf("%s: expected validation error, got nil", tc.name)
			}
		})
	}
}
