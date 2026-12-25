package service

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

	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/util"
)

func newGoogleTestSecret() string { return "test-google-oauth-state-secret-padding" }

func TestGoogleOAuthService_BuildAuthorizeURL_HappyPath(t *testing.T) {
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	svc := NewGoogleOAuthService(newGoogleTestSecret())
	cfg := &model.GoogleOAuthConfig{
		ClientID:     "123.apps.googleusercontent.com",
		ClientSecret: "GOCSPX-secret",
		CallbackURLs: []string{"https://yundian.com/auth/google/callback"},
	}
	now := time.Unix(1_700_000_000, 0)
	u, err := svc.BuildAuthorizeURL("yundian", cfg, 0, now)
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	parsed, err := url.Parse(u)
	if err != nil {
		t.Fatalf("parse url: %v", err)
	}
	if parsed.Scheme != "https" || parsed.Host != "accounts.google.com" || parsed.Path != "/o/oauth2/v2/auth" {
		t.Errorf("unexpected authorize base URL: %s", u)
	}
	q := parsed.Query()
	checks := map[string]string{
		"client_id":     "123.apps.googleusercontent.com",
		"redirect_uri":  "https://yundian.com/auth/google/callback",
		"response_type": "code",
		"scope":         "openid email profile",
		"prompt":        "select_account",
	}
	for k, want := range checks {
		if got := q.Get(k); got != want {
			t.Errorf("query[%q] = %q, want %q", k, got, want)
		}
	}
	state := q.Get("state")
	if state == "" {
		t.Fatal("missing state parameter")
	}
	idx, err := svc.VerifyCallbackState(state, "yundian", now)
	if err != nil {
		t.Fatalf("VerifyCallbackState: %v", err)
	}
	if idx != 0 {
		t.Errorf("callbackIndex = %d, want 0", idx)
	}
}

func TestGoogleOAuthService_BuildAuthorizeURL_ValidationErrors(t *testing.T) {
	svc := NewGoogleOAuthService(newGoogleTestSecret())
	now := time.Unix(1_700_000_000, 0)

	t.Run("nil config", func(t *testing.T) {
		if _, err := svc.BuildAuthorizeURL("yundian", nil, 0, now); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("err = %v, want ErrGoogleNotConfigured", err)
		}
	})

	t.Run("empty client_id", func(t *testing.T) {
		cfg := &model.GoogleOAuthConfig{ClientSecret: "sec", CallbackURLs: []string{"https://x"}}
		if _, err := svc.BuildAuthorizeURL("yundian", cfg, 0, now); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("err = %v, want ErrGoogleNotConfigured", err)
		}
	})

	t.Run("empty client_secret", func(t *testing.T) {
		cfg := &model.GoogleOAuthConfig{ClientID: "cid", CallbackURLs: []string{"https://x"}}
		if _, err := svc.BuildAuthorizeURL("yundian", cfg, 0, now); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("err = %v, want ErrGoogleNotConfigured", err)
		}
	})

	t.Run("empty callback_urls", func(t *testing.T) {
		cfg := &model.GoogleOAuthConfig{ClientID: "cid", ClientSecret: "sec"}
		if _, err := svc.BuildAuthorizeURL("yundian", cfg, 0, now); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("err = %v, want ErrGoogleNotConfigured", err)
		}
	})

	t.Run("callback index out of range", func(t *testing.T) {
		cfg := &model.GoogleOAuthConfig{ClientID: "cid", ClientSecret: "sec", CallbackURLs: []string{"https://a", "https://b"}}
		if _, err := svc.BuildAuthorizeURL("yundian", cfg, -1, now); !errors.Is(err, ErrGoogleCallbackURLMismatch) {
			t.Errorf("negative index err = %v, want ErrGoogleCallbackURLMismatch", err)
		}
		if _, err := svc.BuildAuthorizeURL("yundian", cfg, 2, now); !errors.Is(err, ErrGoogleCallbackURLMismatch) {
			t.Errorf("out-of-range index err = %v, want ErrGoogleCallbackURLMismatch", err)
		}
	})

	t.Run("empty state secret", func(t *testing.T) {
		badSvc := NewGoogleOAuthService("")
		cfg := &model.GoogleOAuthConfig{ClientID: "cid", ClientSecret: "sec", CallbackURLs: []string{"https://a"}}
		if _, err := badSvc.BuildAuthorizeURL("yundian", cfg, 0, now); err == nil {
			t.Error("expected error when state secret is empty")
		}
	})

	t.Run("SetAuthorizeURL and SetHTTPClient(nil) handling", func(t *testing.T) {
		cfg := &model.GoogleOAuthConfig{
			ClientID:     "cid",
			ClientSecret: "sec",
			CallbackURLs: []string{"https://a"},
		}
		s := NewGoogleOAuthService(newGoogleTestSecret())
		s.SetAuthorizeURL("https://auth.example.test/oauth2")
		s.SetHTTPClient(nil)
		if s.httpClient == nil {
			t.Fatal("SetHTTPClient(nil) cleared httpClient")
		}
		u, err := s.BuildAuthorizeURL("yundian", cfg, 0, now)
		if err != nil {
			t.Fatalf("BuildAuthorizeURL with SetAuthorizeURL: %v", err)
		}
		if !strings.HasPrefix(u, "https://auth.example.test/oauth2?") {
			t.Errorf("authorize URL = %q, want prefix https://auth.example.test/oauth2?", u)
		}
	})
}

func TestGoogleOAuthService_VerifyCallbackState(t *testing.T) {
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	svc := NewGoogleOAuthService(newGoogleTestSecret())
	cfg := &model.GoogleOAuthConfig{
		ClientID:     "cid",
		ClientSecret: "sec",
		CallbackURLs: []string{"https://a", "https://b"},
	}
	now := time.Now()
	u, err := svc.BuildAuthorizeURL("yundian", cfg, 1, now)
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	parsed, _ := url.Parse(u)
	state := parsed.Query().Get("state")

	t.Run("wrong appID rejected", func(t *testing.T) {
		if _, err := svc.VerifyCallbackState(state, "other-app", now); err == nil {
			t.Error("expected error for wrong appID")
		}
	})

	t.Run("expired state rejected", func(t *testing.T) {
		if _, err := svc.VerifyCallbackState(state, "yundian", now.Add(10*time.Minute)); err == nil {
			t.Error("expected error for expired state")
		}
	})

	t.Run("valid state then replay rejected", func(t *testing.T) {
		idx, err := svc.VerifyCallbackState(state, "yundian", now.Add(time.Minute))
		if err != nil {
			t.Fatalf("first verify failed: %v", err)
		}
		if idx != 1 {
			t.Errorf("idx = %d, want 1", idx)
		}
		if _, err := svc.VerifyCallbackState(state, "yundian", now.Add(time.Minute)); err == nil {
			t.Error("expected replay rejection on second verify")
		}
	})
}

func TestGoogleOAuthService_ExchangeCode(t *testing.T) {
	cfg := &model.GoogleOAuthConfig{
		ClientID:     "cid.apps.googleusercontent.com",
		ClientSecret: "GOCSPX-secret",
		CallbackURLs: []string{"https://app.example.com/auth/google/callback"},
	}

	t.Run("happy path", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodPost {
				t.Errorf("method = %s, want POST", r.Method)
			}
			if ct := r.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/x-www-form-urlencoded") {
				t.Errorf("Content-Type = %q", ct)
			}
			if acc := r.Header.Get("Accept"); acc != "application/json" {
				t.Errorf("Accept = %q", acc)
			}
			if err := r.ParseForm(); err != nil {
				t.Fatalf("parse form: %v", err)
			}
			wantForm := map[string]string{
				"client_id":     cfg.ClientID,
				"client_secret": cfg.ClientSecret,
				"code":          "auth-code-123",
				"redirect_uri":  cfg.CallbackURLs[0],
				"grant_type":    "authorization_code",
			}
			for k, want := range wantForm {
				if got := r.FormValue(k); got != want {
					t.Errorf("form[%q] = %q, want %q", k, got, want)
				}
			}
			w.Header().Set("Content-Type", "application/json")
			json.NewEncoder(w).Encode(map[string]any{
				"access_token":  "ya29.test-token",
				"expires_in":    3599,
				"refresh_token": "1//ignored-refresh",
				"scope":         "openid email profile",
				"token_type":    "Bearer",
				"id_token":      "eyJ-ignored",
			})
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL(srv.URL)
		tok, err := svc.ExchangeCode(context.Background(), cfg, "auth-code-123", cfg.CallbackURLs[0])
		if err != nil {
			t.Fatalf("ExchangeCode: %v", err)
		}
		if tok != "ya29.test-token" {
			t.Errorf("tok = %q, want ya29.test-token", tok)
		}
	})

	t.Run("nil or incomplete config", func(t *testing.T) {
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		if _, err := svc.ExchangeCode(context.Background(), nil, "c", "https://x"); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("nil cfg err = %v, want ErrGoogleNotConfigured", err)
		}
		if _, err := svc.ExchangeCode(context.Background(), &model.GoogleOAuthConfig{ClientID: "cid"}, "c", "https://x"); !errors.Is(err, ErrGoogleNotConfigured) {
			t.Errorf("missing secret err = %v, want ErrGoogleNotConfigured", err)
		}
	})

	t.Run("empty code", func(t *testing.T) {
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		if _, err := svc.ExchangeCode(context.Background(), cfg, "", cfg.CallbackURLs[0]); err == nil {
			t.Error("expected error for empty code")
		}
	})

	t.Run("non-2xx status 400 JSON error code and 500 HTML", func(t *testing.T) {
		srvJSON := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			w.Write([]byte(`{"error":"redirect_uri_mismatch","error_description":"sensitive raw details"}`))
		}))
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL(srvJSON.URL)
		_, err := svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0])
		srvJSON.Close()
		if !errors.Is(err, ErrGoogleUpstream) {
			t.Fatalf("status 400 JSON: err = %v, want ErrGoogleUpstream", err)
		}
		if !strings.Contains(err.Error(), "redirect_uri_mismatch") || strings.Contains(err.Error(), "sensitive raw details") {
			t.Errorf("unexpected error message: %v", err)
		}

		srvHTML := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
			w.Write([]byte("<html>secret-html-body</html>"))
		}))
		svc.SetAccessTokenURL(srvHTML.URL)
		_, err = svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0])
		srvHTML.Close()
		if !errors.Is(err, ErrGoogleUpstream) {
			t.Fatalf("status 500 HTML: err = %v, want ErrGoogleUpstream", err)
		}
		if strings.Contains(err.Error(), "secret-html-body") {
			t.Errorf("HTML body leaked into error: %v", err)
		}
	})

	t.Run("200 with error JSON", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"error":"invalid_grant","error_description":"Malformed auth code."}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL(srv.URL)
		if _, err := svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0]); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("err = %v, want ErrGoogleUpstream", err)
		}
	})

	t.Run("malformed JSON", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Write([]byte("not json"))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL(srv.URL)
		if _, err := svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0]); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("err = %v, want ErrGoogleUpstream", err)
		}
	})

	t.Run("empty access_token", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"token_type":"Bearer"}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL(srv.URL)
		if _, err := svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0]); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("err = %v, want ErrGoogleUpstream", err)
		}
	})

	t.Run("network error", func(t *testing.T) {
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetAccessTokenURL("http://127.0.0.1:1/token")
		svc.SetHTTPClient(&http.Client{Timeout: 100 * time.Millisecond})
		if _, err := svc.ExchangeCode(context.Background(), cfg, "c", cfg.CallbackURLs[0]); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("err = %v, want ErrGoogleUpstream", err)
		}
	})
}

func TestGoogleOAuthService_FetchGoogleProfile(t *testing.T) {
	t.Run("verified email happy path", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet {
				t.Errorf("method = %s, want GET", r.Method)
			}
			if got := r.Header.Get("Authorization"); got != "Bearer ya29.good" {
				t.Errorf("Authorization = %q, want Bearer ya29.good", got)
			}
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{
				"sub": " 109876543210 ",
				"name": "Alice Doe",
				"given_name": "Alice",
				"email": "  Alice@Example.COM ",
				"email_verified": true,
				"picture": " https://lh3.googleusercontent.com/a/avatar "
			}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetUserInfoURL(srv.URL)
		info, err := svc.FetchGoogleProfile(context.Background(), "ya29.good")
		if err != nil {
			t.Fatalf("FetchGoogleProfile: %v", err)
		}
		if info.Provider != "google" {
			t.Errorf("Provider = %q, want google", info.Provider)
		}
		if info.ProviderUID != "google_109876543210" {
			t.Errorf("ProviderUID = %q, want google_109876543210", info.ProviderUID)
		}
		if info.Email != "alice@example.com" {
			t.Errorf("Email = %q, want alice@example.com", info.Email)
		}
		if info.Nickname != "Alice Doe" {
			t.Errorf("Nickname = %q, want Alice Doe", info.Nickname)
		}
		if info.AvatarURL != "https://lh3.googleusercontent.com/a/avatar" {
			t.Errorf("AvatarURL = %q", info.AvatarURL)
		}
	})

	t.Run("unverified email never leaks into Email or Nickname fallback", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{
				"sub": "109876543210",
				"email": "victim@example.com",
				"email_verified": false
			}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetUserInfoURL(srv.URL)
		info, err := svc.FetchGoogleProfile(context.Background(), "ya29.tok")
		if err != nil {
			t.Fatalf("FetchGoogleProfile: %v", err)
		}
		if info.Email != "" {
			t.Errorf("unverified Email = %q, want empty string", info.Email)
		}
		if info.Nickname != "" {
			t.Errorf("Nickname = %q, must not fall back to unverified email", info.Nickname)
		}
	})

	t.Run("nickname falls back to given_name then verified email", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			if r.URL.Query().Get("case") == "given" {
				w.Write([]byte(`{"sub":"1","given_name":"Bob","email":"bob@example.com","email_verified":true}`))
				return
			}
			w.Write([]byte(`{"sub":"2","email":"Carol@example.com","email_verified":true}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetUserInfoURL(srv.URL + "?case=given")
		info, err := svc.FetchGoogleProfile(context.Background(), "tok")
		if err != nil {
			t.Fatalf("given_name case: %v", err)
		}
		if info.Nickname != "Bob" {
			t.Errorf("Nickname = %q, want Bob", info.Nickname)
		}

		svc.SetUserInfoURL(srv.URL + "?case=email")
		info, err = svc.FetchGoogleProfile(context.Background(), "tok")
		if err != nil {
			t.Fatalf("email fallback case: %v", err)
		}
		if info.Nickname != "carol@example.com" {
			t.Errorf("Nickname = %q, want carol@example.com", info.Nickname)
		}
	})

	t.Run("empty sub rejected as ErrGoogleUpstream", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`{"sub":"   ","email":"a@b.com","email_verified":true}`))
		}))
		defer srv.Close()

		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetUserInfoURL(srv.URL)
		if _, err := svc.FetchGoogleProfile(context.Background(), "tok"); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("err = %v, want ErrGoogleUpstream", err)
		}
	})

	t.Run("upstream 401/403/500 and malformed JSON", func(t *testing.T) {
		for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden, http.StatusInternalServerError} {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(status)
			}))
			svc := NewGoogleOAuthService(newGoogleTestSecret())
			svc.SetUserInfoURL(srv.URL)
			_, err := svc.FetchGoogleProfile(context.Background(), "tok")
			srv.Close()
			if !errors.Is(err, ErrGoogleUpstream) {
				t.Errorf("status %d: err = %v, want ErrGoogleUpstream", status, err)
			}
		}

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Write([]byte("not json"))
		}))
		defer srv.Close()
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		svc.SetUserInfoURL(srv.URL)
		if _, err := svc.FetchGoogleProfile(context.Background(), "tok"); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("malformed json: err = %v, want ErrGoogleUpstream", err)
		}
	})

	t.Run("empty token and network error", func(t *testing.T) {
		svc := NewGoogleOAuthService(newGoogleTestSecret())
		if _, err := svc.FetchGoogleProfile(context.Background(), ""); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("empty token: err = %v, want ErrGoogleUpstream", err)
		}

		svc.SetUserInfoURL("http://127.0.0.1:1/userinfo")
		svc.SetHTTPClient(&http.Client{Timeout: 100 * time.Millisecond})
		if _, err := svc.FetchGoogleProfile(context.Background(), "tok"); !errors.Is(err, ErrGoogleUpstream) {
			t.Errorf("network error: err = %v, want ErrGoogleUpstream", err)
		}
	})
}

func TestGoogleOAuthService_CrossProviderStateRejected(t *testing.T) {
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	secret := newGoogleTestSecret()
	ghSvc := NewGitHubOAuthService(secret)
	googleSvc := NewGoogleOAuthService(secret)
	now := time.Now()

	ghURL, err := ghSvc.BuildAuthorizeURL("intl-website", &model.GitHubOAuthConfig{
		ClientID:     "gh-cid",
		ClientSecret: "gh-sec",
		CallbackURLs: []string{"https://yunhou.ai/auth/callback"},
	}, 0, now)
	if err != nil {
		t.Fatalf("build github authorize url: %v", err)
	}
	ghParsed, err := url.Parse(ghURL)
	if err != nil {
		t.Fatalf("parse github url: %v", err)
	}
	ghState := ghParsed.Query().Get("state")
	if _, err := googleSvc.VerifyCallbackState(ghState, "intl-website", now); !errors.Is(err, util.ErrInvalidState) {
		t.Errorf("google VerifyCallbackState accepted github state: err = %v, want util.ErrInvalidState", err)
	}

	googleURL, err := googleSvc.BuildAuthorizeURL("intl-website", &model.GoogleOAuthConfig{
		ClientID:     "gg-cid",
		ClientSecret: "gg-sec",
		CallbackURLs: []string{"https://yunhou.ai/auth/callback/google"},
	}, 0, now)
	if err != nil {
		t.Fatalf("build google authorize url: %v", err)
	}
	googleParsed, err := url.Parse(googleURL)
	if err != nil {
		t.Fatalf("parse google url: %v", err)
	}
	googleState := googleParsed.Query().Get("state")
	if _, err := ghSvc.VerifyCallbackState(googleState, "intl-website", now); !errors.Is(err, util.ErrInvalidState) {
		t.Errorf("github VerifyCallbackState accepted google state: err = %v, want util.ErrInvalidState", err)
	}
}

func TestGoogleOAuthService_ClientState_RoundTripAndCrossProviderIsolation(t *testing.T) {
	util.ClearSeenNonces()
	t.Cleanup(util.ClearSeenNonces)

	secret := newGoogleTestSecret()
	ghSvc := NewGitHubOAuthService(secret)
	googleSvc := NewGoogleOAuthService(secret)
	now := time.Now()
	clientState := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	googleCfg := &model.GoogleOAuthConfig{
		ClientID:     "gg-cid",
		ClientSecret: "gg-sec",
		CallbackURLs: []string{"https://staging.yunhou.ai/auth/manan-bridge/google"},
	}
	ghCfg := &model.GitHubOAuthConfig{
		ClientID:     "gh-cid",
		ClientSecret: "gh-sec",
		CallbackURLs: []string{"https://staging.yunhou.ai/auth/manan-bridge"},
	}

	t.Run("empty clientState emits v1 and verifies empty", func(t *testing.T) {
		u, err := googleSvc.BuildAuthorizeURLWithClientState("manan-intl", googleCfg, 0, "", now)
		if err != nil {
			t.Fatalf("build: %v", err)
		}
		parsed, _ := url.Parse(u)
		idx, cs, err := googleSvc.VerifyCallbackStateWithClientState(parsed.Query().Get("state"), "manan-intl", now)
		if err != nil || idx != 0 || cs != "" {
			t.Fatalf("verify = (%d, %q, %v), want (0, \"\", nil)", idx, cs, err)
		}
	})

	t.Run("non-empty clientState round-trips and rejects replay", func(t *testing.T) {
		u, err := googleSvc.BuildAuthorizeURLWithClientState("manan-intl", googleCfg, 0, clientState, now)
		if err != nil {
			t.Fatalf("build: %v", err)
		}
		parsed, _ := url.Parse(u)
		state := parsed.Query().Get("state")
		if state == clientState {
			t.Fatal("upstream state must be server-signed, not raw clientState")
		}
		idx, cs, err := googleSvc.VerifyCallbackStateWithClientState(state, "manan-intl", now)
		if err != nil || idx != 0 || cs != clientState {
			t.Fatalf("verify = (%d, %q, %v), want (0, %q, nil)", idx, cs, err, clientState)
		}
		if _, _, err := googleSvc.VerifyCallbackStateWithClientState(state, "manan-intl", now); !errors.Is(err, util.ErrInvalidState) {
			t.Errorf("replay err = %v, want util.ErrInvalidState", err)
		}
	})

	t.Run("invalid clientState returns util.ErrInvalidClientState", func(t *testing.T) {
		for _, bad := range []string{"bad state", "a=b", strings.Repeat("x", 129)} {
			if _, err := googleSvc.BuildAuthorizeURLWithClientState("manan-intl", googleCfg, 0, bad, now); !errors.Is(err, util.ErrInvalidClientState) {
				t.Errorf("bad=%q: err = %v, want util.ErrInvalidClientState", bad, err)
			}
		}
	})

	t.Run("cross-provider v2 states are mutually rejected", func(t *testing.T) {
		ghURL, err := ghSvc.BuildAuthorizeURLWithClientState("manan-intl", ghCfg, 0, clientState, now)
		if err != nil {
			t.Fatalf("build github url: %v", err)
		}
		ghParsed, _ := url.Parse(ghURL)
		ghState := ghParsed.Query().Get("state")
		if _, _, err := googleSvc.VerifyCallbackStateWithClientState(ghState, "manan-intl", now); !errors.Is(err, util.ErrInvalidState) {
			t.Errorf("google accepted github v2 state: err = %v, want util.ErrInvalidState", err)
		}

		ggURL, err := googleSvc.BuildAuthorizeURLWithClientState("manan-intl", googleCfg, 0, clientState, now)
		if err != nil {
			t.Fatalf("build google url: %v", err)
		}
		ggParsed, _ := url.Parse(ggURL)
		ggState := ggParsed.Query().Get("state")
		if _, _, err := ghSvc.VerifyCallbackStateWithClientState(ggState, "manan-intl", now); !errors.Is(err, util.ErrInvalidState) {
			t.Errorf("github accepted google v2 state: err = %v, want util.ErrInvalidState", err)
		}
	})
}
