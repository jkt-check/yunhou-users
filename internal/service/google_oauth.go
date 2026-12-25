package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/util"
)

// Google OAuth 2.0 / OIDC redirect flow boundary (intl deployment):
//
//   - Yunhou is the only holder of each app's Google OAuth client_secret
//     (apps.config.oauth_providers.google.client_secret). The BFF never
//     sees it; Yunhou uses it only when exchanging an auth code at
//     Google's token endpoint.
//   - The state parameter binding is enforced by util.IssueOAuthState /
//     util.VerifyOAuthState (shared with GitHub & WeChat).
//   - Callback URLs are stored per app (apps.config.oauth_providers.google
//     .callback_urls) and validated against the incoming redirect_uri on
//     every redirect request.
//   - The Google access_token Yunhou receives during code exchange is used
//     once against /v1/userinfo and immediately dropped. Google's
//     refresh_token and id_token are discarded; Yunhou manages its own
//     JWT + refresh token lifecycle.
//   - Identity key: provider="google", provider_uid="google_" + sub.
//     Email-merge safety: Email is populated ONLY when email_verified is
//     true, preventing unverified accounts from absorbing existing users.

const (
	googleAuthorizeURL   = "https://accounts.google.com/o/oauth2/v2/auth"
	googleAccessTokenURL = "https://oauth2.googleapis.com/token"
	googleUserInfoURL    = "https://openidconnect.googleapis.com/v1/userinfo"
)

// ErrGoogleNotConfigured signals that apps.config.oauth_providers.google is
// absent or incomplete for the requested app. Mapped to 404 by the handler.
var ErrGoogleNotConfigured = errors.New("google oauth not configured for app")

// ErrGoogleCallbackURLMismatch signals the redirect_uri submitted at redirect
// time is not in the app's google callback_urls whitelist. Mapped to 400.
var ErrGoogleCallbackURLMismatch = errors.New("redirect_uri not in google callback_urls whitelist")

// ErrGoogleUpstream signals a non-recoverable error from Google itself
// (network, non-2xx, decode failure, missing sub). Redirected to BFF with
// #error=auth_failed&reason=google_upstream.
var ErrGoogleUpstream = errors.New("google oauth upstream error")

// GoogleOAuthService drives Google OAuth 2.0 / OIDC authorization URL
// generation, state verification, code exchange, and userinfo fetching.
type GoogleOAuthService struct {
	stateSecret    []byte
	authorizeURL   string
	accessTokenURL string
	userInfoURL    string
	httpClient     *http.Client
}

// NewGoogleOAuthService builds a GoogleOAuthService with canonical Google
// OAuth/OIDC endpoints and a 10s upstream HTTP timeout.
func NewGoogleOAuthService(stateSecret string) *GoogleOAuthService {
	return &GoogleOAuthService{
		stateSecret:    []byte(stateSecret),
		authorizeURL:   googleAuthorizeURL,
		accessTokenURL: googleAccessTokenURL,
		userInfoURL:    googleUserInfoURL,
		httpClient:     &http.Client{Timeout: 10 * time.Second},
	}
}

// SetHTTPClient overrides the HTTP client used for upstream calls (tests).
func (s *GoogleOAuthService) SetHTTPClient(c *http.Client) {
	if c != nil {
		s.httpClient = c
	}
}

// SetAuthorizeURL overrides the upstream authorize endpoint (tests).
func (s *GoogleOAuthService) SetAuthorizeURL(u string) { s.authorizeURL = u }

// SetAccessTokenURL overrides the upstream token exchange endpoint (tests).
func (s *GoogleOAuthService) SetAccessTokenURL(u string) { s.accessTokenURL = u }

// SetUserInfoURL overrides the upstream OIDC userinfo endpoint (tests).
func (s *GoogleOAuthService) SetUserInfoURL(u string) { s.userInfoURL = u }

// googleStateAppBinding domain-separates Google OAuth state MACs from
// GitHub/WeChat states issued for the same app_id (e.g. intl-website),
// preventing cross-provider state replay without changing the shared wire format.
func googleStateAppBinding(appID string) string {
	if appID == "" {
		return ""
	}
	return "google:" + appID
}

// BuildAuthorizeURL assembles the upstream Google OAuth 2.0 authorize URL
// with an HMAC-signed state token binding (appID, callbackIndex).
func (s *GoogleOAuthService) BuildAuthorizeURL(appID string, cfg *model.GoogleOAuthConfig, callbackIndex int, now time.Time) (string, error) {
	return s.BuildAuthorizeURLWithClientState(appID, cfg, callbackIndex, "", now)
}

// BuildAuthorizeURLWithClientState is like BuildAuthorizeURL, optionally
// embedding a validated caller-supplied clientState into a domain-isolated
// Google v2 state token. Empty clientState preserves the legacy v1 format.
func (s *GoogleOAuthService) BuildAuthorizeURLWithClientState(appID string, cfg *model.GoogleOAuthConfig, callbackIndex int, clientState string, now time.Time) (string, error) {
	if cfg == nil || cfg.ClientID == "" || cfg.ClientSecret == "" || len(cfg.CallbackURLs) == 0 {
		return "", ErrGoogleNotConfigured
	}
	if callbackIndex < 0 || callbackIndex >= len(cfg.CallbackURLs) {
		return "", fmt.Errorf("%w: callback_index %d out of range", ErrGoogleCallbackURLMismatch, callbackIndex)
	}
	redirectURI := cfg.CallbackURLs[callbackIndex]

	state, err := util.IssueOAuthStateWithClientState(s.stateSecret, googleStateAppBinding(appID), callbackIndex, clientState, now)
	if err != nil {
		return "", fmt.Errorf("issue state: %w", err)
	}

	q := url.Values{}
	q.Set("client_id", cfg.ClientID)
	q.Set("redirect_uri", redirectURI)
	q.Set("response_type", "code")
	q.Set("scope", "openid email profile")
	q.Set("state", state)
	q.Set("prompt", "select_account")
	return s.authorizeURL + "?" + q.Encode(), nil
}

// VerifyCallbackState verifies the HMAC state echoed on /auth/google/callback
// and returns the bound callbackIndex.
func (s *GoogleOAuthService) VerifyCallbackState(state, expectedAppID string, now time.Time) (int, error) {
	return util.VerifyOAuthState(s.stateSecret, state, googleStateAppBinding(expectedAppID), now)
}

// VerifyCallbackStateWithClientState verifies both v1 (clientState == "")
// and v2 (non-empty clientState) domain-isolated Google callback state tokens.
func (s *GoogleOAuthService) VerifyCallbackStateWithClientState(state, expectedAppID string, now time.Time) (int, string, error) {
	return util.VerifyOAuthStateWithClientState(s.stateSecret, state, googleStateAppBinding(expectedAppID), now)
}

// ExchangeCode exchanges an authorization code at Google's token endpoint
// for a short-lived access_token. Callers must drop the token after calling
// FetchGoogleProfile.
func (s *GoogleOAuthService) ExchangeCode(ctx context.Context, cfg *model.GoogleOAuthConfig, code, redirectURI string) (string, error) {
	if cfg == nil || cfg.ClientID == "" || cfg.ClientSecret == "" {
		return "", ErrGoogleNotConfigured
	}
	if code == "" {
		return "", errors.New("empty code")
	}

	form := url.Values{}
	form.Set("client_id", cfg.ClientID)
	form.Set("client_secret", cfg.ClientSecret)
	form.Set("code", code)
	form.Set("redirect_uri", redirectURI)
	form.Set("grant_type", "authorization_code")

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.accessTokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", fmt.Errorf("build access_token request: %w", err)
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrGoogleUpstream, err)
	}
	defer resp.Body.Close()

	// Check status before JSON decoding so HTML 5xx errors don't surface as decode noise.
	// For JSON 4xx errors (e.g. invalid_grant, redirect_uri_mismatch), surface only the
	// short `error` code to aid operator diagnostics without logging raw upstream payloads.
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errSnippet, _ := io.ReadAll(io.LimitReader(resp.Body, 4*1024))
		var errBody struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(errSnippet, &errBody) == nil && strings.TrimSpace(errBody.Error) != "" {
			return "", fmt.Errorf("%w: access_token endpoint returned %d (%s)", ErrGoogleUpstream, resp.StatusCode, strings.TrimSpace(errBody.Error))
		}
		return "", fmt.Errorf("%w: access_token endpoint returned %d", ErrGoogleUpstream, resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return "", fmt.Errorf("%w: read body: %v", ErrGoogleUpstream, err)
	}

	var parsed struct {
		AccessToken string `json:"access_token"`
		TokenType   string `json:"token_type"`
		Scope       string `json:"scope"`
		Error       string `json:"error"`
		ErrorDesc   string `json:"error_description"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return "", fmt.Errorf("%w: decode: %v", ErrGoogleUpstream, err)
	}
	if parsed.Error != "" {
		return "", fmt.Errorf("%w: %s: %s", ErrGoogleUpstream, parsed.Error, parsed.ErrorDesc)
	}
	if parsed.AccessToken == "" {
		return "", fmt.Errorf("%w: empty access_token in response", ErrGoogleUpstream)
	}
	return parsed.AccessToken, nil
}

// FetchGoogleProfile calls Google's OIDC userinfo endpoint once and maps
// the response to ProviderUserInfo. Only verified emails are propagated so
// unverified accounts cannot hijack existing users via email-merge.
func (s *GoogleOAuthService) FetchGoogleProfile(ctx context.Context, accessToken string) (*ProviderUserInfo, error) {
	if accessToken == "" {
		return nil, fmt.Errorf("%w: empty access token", ErrGoogleUpstream)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.userInfoURL, nil)
	if err != nil {
		return nil, fmt.Errorf("build userinfo request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+accessToken)
	req.Header.Set("Accept", "application/json")

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrGoogleUpstream, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%w: userinfo endpoint returned %d", ErrGoogleUpstream, resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return nil, fmt.Errorf("%w: read userinfo body: %v", ErrGoogleUpstream, err)
	}

	var payload struct {
		Sub           string `json:"sub"`
		Name          string `json:"name"`
		GivenName     string `json:"given_name"`
		Email         string `json:"email"`
		EmailVerified bool   `json:"email_verified"`
		Picture       string `json:"picture"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, fmt.Errorf("%w: decode userinfo: %v", ErrGoogleUpstream, err)
	}

	sub := strings.TrimSpace(payload.Sub)
	if sub == "" {
		return nil, fmt.Errorf("%w: userinfo missing sub", ErrGoogleUpstream)
	}

	// Email-merge safety: only trust email when Google reports email_verified=true.
	verifiedEmail := ""
	if payload.EmailVerified {
		verifiedEmail = normalizeEmail(payload.Email)
	}

	return &ProviderUserInfo{
		Provider:    "google",
		ProviderUID: "google_" + sub,
		Email:       verifiedEmail,
		Nickname:    firstNonEmpty(strings.TrimSpace(payload.Name), strings.TrimSpace(payload.GivenName), verifiedEmail),
		AvatarURL:   strings.TrimSpace(payload.Picture),
	}, nil
}
