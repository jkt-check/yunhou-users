package handler

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"net/url"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/service"
	"github.com/yunhou/users/internal/util"
)

// googleOAuthClock is the wall clock used by the Google redirect + callback
// handlers for state expiry checks. Production wires it to time.Now; tests
// can swap it via installGoogleFixedClock.
var googleOAuthClock = time.Now

type googleOAuthDeps struct {
	svc     *service.GoogleOAuthService
	appRepo appLoader
	authSvc service.AuthServiceInterface
}

// RegisterGoogleOAuthRoutes attaches /redirect and /callback to the given
// router. Called from router.Setup() with an `engine.Group("/auth/google", ...)`
// so the routes resolve at /auth/google/redirect + /auth/google/callback.
func RegisterGoogleOAuthRoutes(engine gin.IRouter, svc *service.GoogleOAuthService, appRepo appLoader, authSvc service.AuthServiceInterface) {
	d := &googleOAuthDeps{svc: svc, appRepo: appRepo, authSvc: authSvc}
	engine.GET("/redirect", d.Redirect)
	engine.GET("/callback", d.Callback)
}

// Redirect handles GET /auth/google/redirect?app_id=...&redirect_uri=...
func (d *googleOAuthDeps) Redirect(c *gin.Context) {
	appID := c.Query("app_id")
	redirectURI := c.Query("redirect_uri")
	clientState := c.Query("state")
	if appID == "" {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "missing app_id"})
		return
	}
	if redirectURI == "" {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "missing redirect_uri"})
		return
	}
	if clientState != "" {
		if err := util.ValidateClientState(clientState); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid state"})
			return
		}
	}

	app, err := d.appRepo.FindByID(c.Request.Context(), appID)
	if err != nil || app == nil {
		log.Printf("google oauth redirect: find app %q: %v", appID, err)
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}
	// Match the not-found status to prevent pre-login app_id enumeration.
	if !app.IsActive {
		log.Printf("google oauth redirect: app %q inactive", appID)
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}

	cfg, callbackIdx, err := lookupGoogleConfig(app, redirectURI)
	if err != nil {
		switch {
		case errors.Is(err, service.ErrGoogleNotConfigured):
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "google login not configured"})
		case errors.Is(err, service.ErrGoogleCallbackURLMismatch):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "redirect_uri not in callback_urls whitelist"})
		default:
			log.Printf("google oauth redirect: lookup config: %v", err)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to read app config"})
		}
		return
	}

	authorizeURL, err := d.svc.BuildAuthorizeURLWithClientState(appID, cfg, callbackIdx, clientState, googleOAuthClock())
	if err != nil {
		if errors.Is(err, util.ErrInvalidClientState) {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid state"})
			return
		}
		log.Printf("google oauth redirect: build authorize url: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to build authorize url"})
		return
	}
	c.Redirect(http.StatusFound, authorizeURL)
}

// Callback handles GET /auth/google/callback?code=...&state=...&app_id=...
func (d *googleOAuthDeps) Callback(c *gin.Context) {
	if upstreamErr := c.Query("error"); upstreamErr != "" {
		desc := c.Query("error_description")
		appID := c.Query("app_id")
		state := c.Query("state")
		if appID != "" && state != "" {
			if idx, clientState, err := d.svc.VerifyCallbackStateWithClientState(state, appID, googleOAuthClock()); err == nil {
				if app, err := d.appRepo.FindByID(c.Request.Context(), appID); err == nil && app != nil {
					cfg, _, lerr := lookupGoogleConfig(app, "")
					if lerr == nil && idx >= 0 && idx < len(cfg.CallbackURLs) {
						frag := url.Values{}
						frag.Set("error", upstreamErr)
						if desc != "" {
							frag.Set("error_description", desc)
						}
						if clientState != "" {
							frag.Set("state", clientState)
						}
						c.Redirect(http.StatusFound, redirectWithFragment(cfg.CallbackURLs[idx], frag))
						return
					}
				}
			}
		}
		log.Printf("google oauth callback: upstream error %q (%q) with unverifiable state", upstreamErr, desc)
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "authorization failed"})
		return
	}

	appID := c.Query("app_id")
	code := c.Query("code")
	state := c.Query("state")
	if appID == "" {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "missing app_id"})
		return
	}
	if code == "" || state == "" {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "missing code or state"})
		return
	}

	verifiedIdx, clientState, err := d.svc.VerifyCallbackStateWithClientState(state, appID, googleOAuthClock())
	if err != nil {
		log.Printf("google oauth callback: state verify: %v", err)
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid state"})
		return
	}

	app, err := d.appRepo.FindByID(c.Request.Context(), appID)
	if err != nil || app == nil {
		log.Printf("google oauth callback: find app %q: %v", appID, err)
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}

	cfg, _, err := lookupGoogleConfig(app, "")
	if err != nil {
		if errors.Is(err, service.ErrGoogleNotConfigured) {
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "google login not configured"})
			return
		}
		log.Printf("google oauth callback: lookup config: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "invalid app config"})
		return
	}
	if verifiedIdx < 0 || verifiedIdx >= len(cfg.CallbackURLs) {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid callback index"})
		return
	}
	redirectURI := cfg.CallbackURLs[verifiedIdx]
	if !app.IsActive {
		log.Printf("google oauth callback: app %q inactive", appID)
		c.Redirect(http.StatusFound, redirectWithErrorFragmentWithState(redirectURI, "auth_failed", "app_disabled", clientState))
		return
	}

	accessToken, err := d.svc.ExchangeCode(c.Request.Context(), cfg, code, redirectURI)
	if err != nil {
		log.Printf("google oauth callback: exchange code: %v", err)
		if errors.Is(err, service.ErrGoogleUpstream) {
			c.Redirect(http.StatusFound, redirectWithErrorFragmentWithState(redirectURI, "auth_failed", "google_upstream", clientState))
			return
		}
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "exchange code"})
		return
	}

	profile, err := d.svc.FetchGoogleProfile(c.Request.Context(), accessToken)
	if err != nil {
		log.Printf("google oauth callback: fetch profile: %v", err)
		if errors.Is(err, service.ErrGoogleUpstream) {
			c.Redirect(http.StatusFound, redirectWithErrorFragmentWithState(redirectURI, "auth_failed", "google_upstream", clientState))
			return
		}
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "fetch profile"})
		return
	}

	resp, err := d.authSvc.LoginWithProfile(c.Request.Context(), service.LoginWithProfileRequest{
		Profile: profile,
		AppID:   appID,
	})
	if err != nil {
		log.Printf("google oauth callback: auth login: %v", err)
		if isExpectedAuthErr(err) {
			c.Redirect(http.StatusFound, redirectWithErrorFragmentWithState(redirectURI, "auth_failed", authErrReason(err), clientState))
			return
		}
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "login failed"})
		return
	}

	c.Redirect(http.StatusFound, buildCallbackRedirectURLWithState(redirectURI, resp, clientState))
}

// lookupGoogleConfig extracts the Google OAuth config from app.Config.
// When redirectURI is non-empty, returns the matching whitelist index;
// when empty (callback path), callers overwrite index from verified state.
func lookupGoogleConfig(app *model.App, redirectURI string) (cfg *model.GoogleOAuthConfig, callbackIdx int, err error) {
	if app == nil || len(app.Config) == 0 {
		return nil, 0, service.ErrGoogleNotConfigured
	}
	var ac model.AppConfig
	if err := json.Unmarshal(app.Config, &ac); err != nil {
		return nil, 0, err
	}
	if ac.OAuthProviders == nil || ac.OAuthProviders.Google == nil {
		return nil, 0, service.ErrGoogleNotConfigured
	}
	cfg = ac.OAuthProviders.Google
	if cfg.ClientID == "" || cfg.ClientSecret == "" || len(cfg.CallbackURLs) == 0 {
		return nil, 0, service.ErrGoogleNotConfigured
	}
	if redirectURI == "" {
		return cfg, 0, nil
	}
	want := normalizeCallbackURLForCompare(redirectURI)
	for i, u := range cfg.CallbackURLs {
		if normalizeCallbackURLForCompare(u) == want {
			return cfg, i, nil
		}
	}
	return nil, 0, service.ErrGoogleCallbackURLMismatch
}
