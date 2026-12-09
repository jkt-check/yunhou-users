package handler

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/lib/pq"
	"github.com/yunhou/users/internal/middleware"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/service"
	"github.com/yunhou/users/internal/util"
)

// ProviderTokenLookup is the subset of ProviderTokenService the handler uses.
// Defined here so the handler can be tested without spinning up the full
// service stack.
//
// NewAppHandler tolerates a nil providerToken ONLY for unit tests that don't
// exercise GetProviderToken (CreateApp / UpdateApp). The production router
// MUST pass a non-nil providerToken; GetProviderToken panics defensively if
// it sees nil, so the misconfiguration fails fast at request time rather than
// silently returning 5xx-shaped data from a missing dependency.
type ProviderTokenLookup interface {
	Get(ctx context.Context, appID, channel string) (*model.ProviderToken, error)
}

type AppRepoInterface interface {
	List(context.Context) ([]model.App, error)
	FindByID(context.Context, string) (*model.App, error)
	Create(context.Context, *model.App) error
	Update(context.Context, *model.App) error
	RotateSecretHash(ctx context.Context, appID, newHash string) error
}

// AuditLogWriter is the subset of repo.AuditLogRepo the app handler uses
// to record admin mutations. Defined here so handler tests can inject a
// fake without a DB.
//
// NewAppHandler tolerates a nil audit writer ONLY for unit tests that
// don't exercise CreateApp / UpdateApp / RotateSecret (the same
// test-only nil contract as providerToken). The production router MUST
// pass a non-nil writer: the mutation handlers log loudly and skip the
// record rather than panicking mid-request, but a deployment wiring nil
// is a misconfiguration that must show up in startup review.
type AuditLogWriter interface {
	Insert(ctx context.Context, a *model.AuditLog) error
}

type AppHandler struct {
	appRepo       AppRepoInterface
	providerToken ProviderTokenLookup
	audit         AuditLogWriter
}

func NewAppHandler(appRepo AppRepoInterface, providerToken ProviderTokenLookup, audit AuditLogWriter) *AppHandler {
	return &AppHandler{appRepo: appRepo, providerToken: providerToken, audit: audit}
}

// redactedSecret masks server-side-only credential fields in API responses.
const redactedSecret = "***"

// callerApp returns the InternalAppAuth-authenticated app from the gin
// context, or nil when the middleware didn't run (unit tests that register
// handlers bare must set middleware.ContextApp themselves).
func callerApp(c *gin.Context) *model.App {
	if v, ok := c.Get(middleware.ContextApp); ok {
		if app, ok := v.(*model.App); ok {
			return app
		}
	}
	return nil
}

// selfAppOnly enforces per-app isolation on /apps/:id and /admin/apps/:id
// routes: the caller may only operate on its own app row. InternalAppAuth
// proves possession of *a* valid app secret, but every app secret is equally
// powerful — without this check one leaked secret could read, reconfigure,
// rotate, or disable every other app (including exfiltrating the provider
// credentials stored in apps.config). Returns nil (after writing the 403
// response) when the caller targets a different app.
func selfAppOnly(c *gin.Context) *model.App {
	caller := callerApp(c)
	if caller != nil && caller.AppID == c.Param("id") {
		return caller
	}
	log.Printf("app authz: caller %q denied access to app %q", callerAppID(c), c.Param("id"))
	c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "apps may only access their own app"})
	return nil
}

func callerAppID(c *gin.Context) string {
	if app := callerApp(c); app != nil {
		return app.AppID
	}
	return ""
}

// callerAppName returns the authenticated caller's display name for audit
// context, or "" when the middleware didn't run (bare unit-test mounts).
func callerAppName(c *gin.Context) string {
	if app := callerApp(c); app != nil {
		return app.Name
	}
	return ""
}

// writeAppAudit appends an audit_log row for an app admin mutation
// (audit I-3 — CreateApp / UpdateApp / RotateSecret previously wrote
// nothing, despite the router comment claiming rotate-secret had "its own
// audit trail"). The record carries the authenticated caller (admin:<appID>
// via adminActorID), the app identity, and a structured context — and
// NEVER any secret material: UpdateApp's context lists which fields
// changed but never config values (they hold live provider credentials),
// and RotateSecret records only that a rotation happened (the plaintext
// exists solely in the one-time response body).
//
// The mutation itself has already committed when this runs (the app repo
// has no tx-scoped variants), so an audit-insert failure cannot roll the
// mutation back — it is logged loudly for operator follow-up instead.
// A nil writer (unit tests only) is likewise logged loudly and skipped.
func (h *AppHandler) writeAppAudit(c *gin.Context, action, appID, appName string, ctxData map[string]any) {
	actor := adminActorID(c)
	if h.audit == nil {
		log.Printf("FATAL: app audit disabled (nil writer): action=%s app=%s actor=%s", action, appID, actor)
		return
	}
	target := "app:" + appID
	data, err := json.Marshal(ctxData)
	if err != nil {
		log.Printf("app audit marshal failed: action=%s app=%s actor=%s: %v", action, appID, actor, err)
		return
	}
	if err := h.audit.Insert(c.Request.Context(), &model.AuditLog{
		Actor:   actor,
		Action:  action,
		Target:  &target,
		Tags:    []string{"app_admin"},
		Context: data,
	}); err != nil {
		log.Printf("app audit insert failed (mutation already committed): action=%s app=%s actor=%s: %v", action, appID, actor, err)
	}
}

// unmaskSecret resolves one secret field during UpdateApp's config merge
// (audit I-9). GET responses mask secret config values as redactedSecret
// ("***", see redactAppConfigSecrets); a read-modify-write client that
// PATCHes the masked document back must not silently overwrite the stored
// secret with the sentinel. When the incoming value IS the sentinel we
// preserve the stored value; a sentinel with no stored value to preserve
// is a client error (400) rather than persisting a literal "***" that
// would break the provider flow. Any non-sentinel value — including a
// genuine new secret — passes through unchanged.
func unmaskSecret(field, incoming, stored string) (string, error) {
	if incoming != redactedSecret {
		return incoming, nil
	}
	if stored == "" {
		return "", fmt.Errorf("config %s is the masked sentinel %q but no stored value exists; send the real secret value", field, redactedSecret)
	}
	return stored, nil
}

// restoreMaskedAppConfigSecrets mirrors redactAppConfigSecrets field-for-
// field: exactly the four secret-bearing config values the GET masking
// rewrites get sentinel preservation on PATCH, and no other key. Non-
// secret keys holding a literal "***" (e.g. brand.name) are written as-is
// — only masked-secret keys are special.
func restoreMaskedAppConfigSecrets(incoming, stored *model.AppConfig) error {
	var storedPaypalSecret, storedWeChatPayKey, storedGitHubSecret, storedGoogleSecret, storedWeChatSecret string
	if sp := stored.PaymentProviders; sp != nil {
		if p := sp.Paypal; p != nil {
			storedPaypalSecret = p.ClientSecret
		}
		if w := sp.WeChatPay; w != nil {
			storedWeChatPayKey = w.APIv3Key
		}
	}
	if so := stored.OAuthProviders; so != nil {
		if g := so.GitHub; g != nil {
			storedGitHubSecret = g.ClientSecret
		}
		if g := so.Google; g != nil {
			storedGoogleSecret = g.ClientSecret
		}
		if w := so.WeChat; w != nil {
			storedWeChatSecret = w.AppSecret
		}
	}
	if pp := incoming.PaymentProviders; pp != nil {
		if p := pp.Paypal; p != nil {
			v, err := unmaskSecret("payment_providers.paypal.client_secret", p.ClientSecret, storedPaypalSecret)
			if err != nil {
				return err
			}
			p.ClientSecret = v
		}
		if w := pp.WeChatPay; w != nil {
			v, err := unmaskSecret("payment_providers.wechat_pay.api_v3_key", w.APIv3Key, storedWeChatPayKey)
			if err != nil {
				return err
			}
			w.APIv3Key = v
		}
	}
	if op := incoming.OAuthProviders; op != nil {
		if g := op.GitHub; g != nil {
			v, err := unmaskSecret("oauth_providers.github.client_secret", g.ClientSecret, storedGitHubSecret)
			if err != nil {
				return err
			}
			g.ClientSecret = v
		}
		if g := op.Google; g != nil {
			v, err := unmaskSecret("oauth_providers.google.client_secret", g.ClientSecret, storedGoogleSecret)
			if err != nil {
				return err
			}
			g.ClientSecret = v
		}
		if w := op.WeChat; w != nil {
			v, err := unmaskSecret("oauth_providers.wechat.app_secret", w.AppSecret, storedWeChatSecret)
			if err != nil {
				return err
			}
			w.AppSecret = v
		}
	}
	return nil
}

// rejectMaskedSentinelAtCreate guards CreateApp: on create there is no
// stored value a "***" sentinel could stand for, and validateAppConfig
// would happily accept the literal as a real (wrong) secret, silently
// breaking the provider flow. The sentinel is only meaningful on update.
func rejectMaskedSentinelAtCreate(cfg *model.AppConfig) error {
	check := func(field, v string) error {
		if v == redactedSecret {
			return fmt.Errorf("config %s must not be the masked sentinel %q on create; send the real secret value", field, redactedSecret)
		}
		return nil
	}
	if pp := cfg.PaymentProviders; pp != nil {
		if p := pp.Paypal; p != nil {
			if err := check("payment_providers.paypal.client_secret", p.ClientSecret); err != nil {
				return err
			}
		}
		if w := pp.WeChatPay; w != nil {
			if err := check("payment_providers.wechat_pay.api_v3_key", w.APIv3Key); err != nil {
				return err
			}
		}
	}
	if op := cfg.OAuthProviders; op != nil {
		if g := op.GitHub; g != nil {
			if err := check("oauth_providers.github.client_secret", g.ClientSecret); err != nil {
				return err
			}
		}
		if g := op.Google; g != nil {
			if err := check("oauth_providers.google.client_secret", g.ClientSecret); err != nil {
				return err
			}
		}
		if w := op.WeChat; w != nil {
			if err := check("oauth_providers.wechat.app_secret", w.AppSecret); err != nil {
				return err
			}
		}
	}
	return nil
}

// redactAppConfigSecrets returns a copy of app whose Config has every
// server-side-only credential field masked. apps.config stores provider
// secrets the server must read (paypal client_secret, oauth app secrets,
// wechat pay api_v3_key — see the boundary contracts in model/app.go);
// none of them may cross the API boundary, or a response-body capture
// (proxy log, client persistence) hands the reader live provider
// credentials. Fails closed (config dropped) when it can't be parsed.
func redactAppConfigSecrets(app *model.App) *model.App {
	if app == nil || len(app.Config) == 0 {
		return app
	}
	out := *app
	var cfg model.AppConfig
	if err := json.Unmarshal(app.Config, &cfg); err != nil {
		out.Config = nil
		return &out
	}
	if pp := cfg.PaymentProviders; pp != nil {
		if pp.Paypal != nil && pp.Paypal.ClientSecret != "" {
			pp.Paypal.ClientSecret = redactedSecret
		}
		if pp.WeChatPay != nil && pp.WeChatPay.APIv3Key != "" {
			pp.WeChatPay.APIv3Key = redactedSecret
		}
	}
	if op := cfg.OAuthProviders; op != nil {
		if op.GitHub != nil && op.GitHub.ClientSecret != "" {
			op.GitHub.ClientSecret = redactedSecret
		}
		if op.Google != nil && op.Google.ClientSecret != "" {
			op.Google.ClientSecret = redactedSecret
		}
		if op.WeChat != nil && op.WeChat.AppSecret != "" {
			op.WeChat.AppSecret = redactedSecret
		}
	}
	masked, err := json.Marshal(cfg)
	if err != nil {
		out.Config = nil
		return &out
	}
	out.Config = masked
	return &out
}

func (h *AppHandler) ListApps(c *gin.Context) {
	apps, err := h.appRepo.List(c.Request.Context())
	if err != nil {
		log.Printf("list apps error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to list apps"})
		return
	}
	// Scope the listing to the caller's own app — same isolation rule as
	// selfAppOnly. There is no legitimate "see every app's config" use case
	// for an internal app, and the rows carry provider credentials.
	caller := callerAppID(c)
	out := make([]*model.App, 0, 1)
	for i := range apps {
		if apps[i].AppID == caller {
			out = append(out, redactAppConfigSecrets(&apps[i]))
		}
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": out})
}

func (h *AppHandler) GetApp(c *gin.Context) {
	if selfAppOnly(c) == nil {
		return
	}
	app, err := h.appRepo.FindByID(c.Request.Context(), c.Param("id"))
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}
	if err != nil {
		log.Printf("get app error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load app"})
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": redactAppConfigSecrets(app)})
}

func (h *AppHandler) CreateApp(c *gin.Context) {
	var req struct {
		AppID       string          `json:"app_id" binding:"required"`
		Name        string          `json:"name" binding:"required"`
		Description string          `json:"description"`
		Config      json.RawMessage `json:"config,omitempty"`
	}
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return
	}

	// Re-marshal the validated config rather than persisting the raw bytes
	// the caller sent. The typed unmarshal above silently drops unknown
	// fields; persisting the original raw bytes would let operator typos
	// (or future-deprecated keys) linger in the DB un-rendered. Round-
	// tripping through AppConfig also normalises key ordering, which
	// keeps config equality checks stable across deployments.
	var configBytes json.RawMessage
	if req.Config != nil {
		var cfg model.AppConfig
		if uerr := json.Unmarshal(req.Config, &cfg); uerr != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid config: " + uerr.Error()})
			return
		}
		if verr := validateAppConfig(&cfg); verr != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": verr.Error()})
			return
		}
		// On create there is no stored value a "***" sentinel could stand
		// for — reject it rather than persist a literal sentinel as the
		// app's real provider secret (audit I-9).
		if serr := rejectMaskedSentinelAtCreate(&cfg); serr != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": serr.Error()})
			return
		}
		var merr error
		configBytes, merr = json.Marshal(cfg)
		if merr != nil {
			log.Printf("marshal validated app config: %v", merr)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to canonicalise config"})
			return
		}
	}

	// Generate a fresh shared secret BEFORE the DB write so a util error
	// never leaves a half-initialised app row behind. The plaintext is
	// returned to the caller exactly once; only the bcrypt hash is persisted.
	plaintext, hash, err := util.GenerateSecret()
	if err != nil {
		log.Printf("generate app secret error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to generate app secret"})
		return
	}

	app := &model.App{
		AppID:       req.AppID,
		Name:        req.Name,
		Description: req.Description,
		IsActive:    true,
		Config:      configBytes, // canonical JSONB; repo COALESCE handles NULL
		SecretHash:  hash,
	}
	if err := h.appRepo.Create(c.Request.Context(), app); err != nil {
		log.Printf("create app error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to create app"})
		return
	}
	h.writeAppAudit(c, "app.create", app.AppID, app.Name, map[string]any{
		"name":            app.Name,
		"description":     app.Description,
		"config_provided": configBytes != nil,
		"note":            "endpoint has no operator reason field",
	})

	// data.secret is the only place the plaintext ever appears — capture it
	// client-side. After this response the server only has the bcrypt hash.
	c.JSON(http.StatusCreated, gin.H{"code": 0, "data": gin.H{
		"app":    redactAppConfigSecrets(app),
		"secret": plaintext,
	}})
}

// RotateSecret handles POST /admin/apps/:id/rotate-secret. The auth middleware
// (X-App-ID + X-App-Secret) has already verified the caller's existing secret
// before this handler runs — this endpoint is gated by the admin group, and
// selfAppOnly restricts it to the caller's own app (rotating someone else's
// secret would be a one-request takeover/lockout). We hand the caller a
// fresh plaintext, hash it, and persist. The old secret stops working the
// moment the UPDATE commits.
func (h *AppHandler) RotateSecret(c *gin.Context) {
	if selfAppOnly(c) == nil {
		return
	}
	id := c.Param("id")

	plaintext, hash, err := util.GenerateSecret()
	if err != nil {
		log.Printf("generate app secret error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to generate app secret"})
		return
	}
	if err := h.appRepo.RotateSecretHash(c.Request.Context(), id, hash); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
			return
		}
		log.Printf("rotate secret error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to rotate app secret"})
		return
	}
	// Must-record (audit I-3): the row proves WHICH app had its credential
	// rotated and by WHOM, never the new value — the plaintext exists only
	// in the one-time response below.
	h.writeAppAudit(c, "app.rotate_secret", id, callerAppName(c), map[string]any{
		"rotated": true,
		"note":    "plaintext returned once in the response; never written to audit",
	})

	c.JSON(http.StatusOK, gin.H{"code": 0, "data": gin.H{"secret": plaintext}})
}

func (h *AppHandler) UpdateApp(c *gin.Context) {
	if selfAppOnly(c) == nil {
		return
	}
	id := c.Param("id")
	app, err := h.appRepo.FindByID(c.Request.Context(), id)
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}
	if err != nil {
		log.Printf("update app lookup error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load app"})
		return
	}

	var req struct {
		Name        *string          `json:"name"`
		Description *string          `json:"description"`
		IsActive    *bool            `json:"is_active"`
		Config      *json.RawMessage `json:"config,omitempty"`
	}
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return
	}

	if req.Name != nil {
		trimmed := strings.TrimSpace(*req.Name)
		if trimmed == "" {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "name must not be empty"})
			return
		}
		app.Name = trimmed
	}
	if req.Description != nil {
		app.Description = *req.Description
	}
	if req.IsActive != nil {
		app.IsActive = *req.IsActive
	}
	if req.Config != nil {
		var cfg model.AppConfig
		if err := json.Unmarshal(*req.Config, &cfg); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid config: " + err.Error()})
			return
		}
		// Sentinel preservation (audit I-9): recognize the GET masking
		// sentinel on the four secret fields and keep the stored value
		// instead of persisting "***" — otherwise a read-modify-write
		// client silently clobbers the real secret. Must run BEFORE
		// validateAppConfig so the preserved value satisfies the
		// required-field checks. Mirror of redactAppConfigSecrets: only
		// masked-secret keys are treated specially.
		var storedCfg model.AppConfig
		if len(app.Config) > 0 {
			if err := json.Unmarshal(app.Config, &storedCfg); err != nil {
				log.Printf("update app: stored config for %q not parseable: %v", id, err)
				c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load app"})
				return
			}
		}
		if err := restoreMaskedAppConfigSecrets(&cfg, &storedCfg); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": err.Error()})
			return
		}
		if err := validateAppConfig(&cfg); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": err.Error()})
			return
		}
		// Re-marshal the validated config (same canonicalisation as CreateApp)
		// so an operator typo or future-deprecated key that the typed unmarshal
		// silently dropped cannot linger in the DB through a PATCH. Persisting
		// the raw bytes here would mean the same logical config can have two
		// different on-disk shapes depending on whether the row was POSTed or
		// later PATCHed.
		canonical, merr := json.Marshal(cfg)
		if merr != nil {
			log.Printf("marshal validated app config: %v", merr)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to canonicalise config"})
			return
		}
		app.Config = canonical
	}

	if err := h.appRepo.Update(c.Request.Context(), app); err != nil {
		log.Printf("update app error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to update app"})
		return
	}
	// Audit I-3: record which fields changed, never the config values
	// (apps.config holds live provider credentials).
	changed := make([]string, 0, 4)
	if req.Name != nil {
		changed = append(changed, "name")
	}
	if req.Description != nil {
		changed = append(changed, "description")
	}
	if req.IsActive != nil {
		changed = append(changed, "is_active")
	}
	if req.Config != nil {
		changed = append(changed, "config")
	}
	h.writeAppAudit(c, "app.update", app.AppID, app.Name, map[string]any{
		"fields_changed": changed,
		"config_changed": req.Config != nil,
		"note":           "endpoint has no operator reason field; config values never audited",
	})

	c.JSON(http.StatusOK, gin.H{"code": 0, "data": redactAppConfigSecrets(app)})
}

// GetProviderToken handles GET /apps/:id/provider-token/:channel.
//
// Auth is via the InternalAppAuth middleware (X-App-ID + X-App-Secret
// headers) — mounted in router.go on the same group as the other /apps
// routes. The middleware verifies the caller's app_id matches an active app
// AND the X-App-Secret bcrypt-verifies against apps.secret_hash; selfAppOnly
// then pins the request to the caller's own app so one app can never pull a
// live provider access token belonging to another app. The service
// layer additionally loads apps.config.payment_providers.<channel> to read
// the credentials before calling the provider.
func (h *AppHandler) GetProviderToken(c *gin.Context) {
	if selfAppOnly(c) == nil {
		return
	}
	appID := c.Param("id")
	channel := c.Param("channel")
	// Defensive nil-check: production router always wires a real
	// providerToken; if a deployment ships without one, fail loudly here
	// so the misconfig surfaces in load tests rather than silently 500ing
	// downstream where the cause is harder to trace.
	if h.providerToken == nil {
		log.Printf("FATAL: GetProviderToken called with nil dependency (appID=%s channel=%s)", appID, channel)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "provider token service unavailable"})
		return
	}
	tok, err := h.providerToken.Get(c.Request.Context(), appID, channel)
	if err != nil {
		switch {
		case errors.Is(err, service.ErrUnsupportedChannel):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "unsupported channel"})
		case errors.Is(err, service.ErrAppNotFound):
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		case errors.Is(err, service.ErrAppInactive):
			c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "app is disabled"})
		case errors.Is(err, service.ErrProviderNotConfigured):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "provider not configured for app"})
		default:
			c.JSON(http.StatusBadGateway, gin.H{"code": 502, "message": "provider upstream error"})
		}
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": tok})
}

// validateAppConfig ensures any configured payment provider has all required
// fields. Operators can leave payment_providers entirely absent (no providers
// configured) or include only the providers they intend to use; missing or
// malformed fields surface as 400 from the handler.
func validateAppConfig(cfg *model.AppConfig) error {
	if cfg.PaymentProviders == nil {
		// fall through — OAuthProviders is a separate block
	} else {
		if p := cfg.PaymentProviders.Paypal; p != nil {
			if p.ClientID == "" || p.ClientSecret == "" || p.WebhookID == "" {
				return errors.New("paypal: client_id, client_secret, webhook_id are required")
			}
			if p.Mode != "live" && p.Mode != "sandbox" {
				return errors.New("paypal.mode must be live or sandbox")
			}
		}
	}
	if gh := cfg.OAuthProviders; gh != nil {
		if g := gh.GitHub; g != nil {
			if err := validateGitHubOAuthConfig(g); err != nil {
				return err
			}
		}
		if g := gh.Google; g != nil {
			if err := validateGoogleOAuthConfig(g); err != nil {
				return err
			}
		}
		if w := gh.WeChat; w != nil {
			if err := validateWeChatOAuthConfig(w); err != nil {
				return err
			}
		}
	}
	return nil
}

// validateClientOAuthConfig enforces the boundary contract for client_id +
// client_secret + callback_urls OAuth providers (GitHub / Google).
func validateClientOAuthConfig(provider, clientID, clientSecret string, callbackURLs []string) error {
	prefix := "oauth_providers." + provider
	if clientID == "" {
		return errors.New(prefix + ".client_id is required")
	}
	if clientSecret == "" {
		return errors.New(prefix + ".client_secret is required")
	}
	if len(callbackURLs) == 0 {
		return errors.New(prefix + ".callback_urls must list at least one URL")
	}
	seen := make(map[string]struct{}, len(callbackURLs))
	for _, u := range callbackURLs {
		if u == "" {
			return errors.New(prefix + ".callback_urls entries must not be empty")
		}
		// Restrict to https (callback URLs go over the wire carrying tokens);
		// http is allowed only on loopback for local dev.
		if !isAcceptableCallbackURL(u) {
			return errors.New(prefix + ".callback_urls entries must be https:// or http://127.0.0.1 / http://localhost")
		}
		if _, dup := seen[u]; dup {
			return errors.New(prefix + ".callback_urls must not contain duplicates")
		}
		seen[u] = struct{}{}
	}
	return nil
}

// validateGitHubOAuthConfig enforces the boundary contract for a GitHub
// OAuth App stored in apps.config.oauth_providers.github. Required when the
// block is present; absence of the block means "GitHub login disabled for
// this app" and is allowed.
func validateGitHubOAuthConfig(g *model.GitHubOAuthConfig) error {
	return validateClientOAuthConfig("github", g.ClientID, g.ClientSecret, g.CallbackURLs)
}

// validateGoogleOAuthConfig enforces the boundary contract for a Google
// OAuth 2.0 Web Application stored in apps.config.oauth_providers.google.
func validateGoogleOAuthConfig(g *model.GoogleOAuthConfig) error {
	return validateClientOAuthConfig("google", g.ClientID, g.ClientSecret, g.CallbackURLs)
}

// wechatAppIDPattern matches WeChat Open Platform 网站应用 AppID format:
// "wx" + 16 hex chars. The "wx" prefix is always lowercase per Tencent's
// assignment convention, so we anchor it as case-sensitive; the hex
// tail is accepted case-insensitively because operators have
// reported real assignments issued with uppercase A-F, and a case
// mismatch would otherwise lock them out at admin time. Validating
// the pattern catches typos before they hit the live WeChat endpoint
// and surface as a confusing errcode=40013.
var wechatAppIDPattern = regexp.MustCompile(`^wx[0-9a-fA-F]{16}$`)

// validateWeChatOAuthConfig enforces the boundary contract for a WeChat
// Open Platform 网站应用 stored in apps.config.oauth_providers.wechat.
// Required when the block is present; absence of the block means
// "WeChat login disabled for this app" and is allowed.
func validateWeChatOAuthConfig(w *model.WeChatOAuthConfig) error {
	if w.AppID == "" {
		return errors.New("oauth_providers.wechat.app_id is required")
	}
	if !wechatAppIDPattern.MatchString(w.AppID) {
		return errors.New("oauth_providers.wechat.app_id must match ^wx[0-9a-fA-F]{16}$")
	}
	if len(w.AppSecret) != 32 {
		return errors.New("oauth_providers.wechat.app_secret must be 32 chars")
	}
	if len(w.CallbackURLs) == 0 {
		return errors.New("oauth_providers.wechat.callback_urls must list at least one URL")
	}
	seen := make(map[string]struct{}, len(w.CallbackURLs))
	for _, u := range w.CallbackURLs {
		if u == "" {
			return errors.New("oauth_providers.wechat.callback_urls entries must not be empty")
		}
		if !isAcceptableCallbackURL(u) {
			return errors.New("oauth_providers.wechat.callback_urls entries must be https:// or http://127.0.0.1 / http://localhost")
		}
		if _, dup := seen[u]; dup {
			return errors.New("oauth_providers.wechat.callback_urls must not contain duplicates")
		}
		seen[u] = struct{}{}
	}
	return nil
}

// isAcceptableCallbackURL permits https URLs in production and loopback
// http URLs for local development. Anything else is rejected to prevent
// tokens being shipped to a non-localhost cleartext endpoint by accident.
func isAcceptableCallbackURL(u string) bool {
	if len(u) >= 8 && u[:8] == "https://" {
		return true
	}
	if len(u) >= 7 && u[:7] == "http://" {
		rest := u[7:]
		// strip path/port. IPv6 hosts (e.g. "[::1]:3000") start with "["
		// and end with "]" — handle them as a special case so we don't
		// trip on the embedded ":" separator. IPv4-mapped IPv6 loopback
		// ("[::ffff:127.0.0.1]") is also loopback, just spelled with the
		// RFC 4291 §2.5.5.2 mapping form — accept it for parity.
		if len(rest) > 0 && rest[0] == '[' {
			end := strings.IndexByte(rest, ']')
			if end < 0 {
				return false
			}
			host := rest[1:end]
			if host == "::1" || host == "127.0.0.1" {
				return true
			}
			if strings.HasPrefix(host, "::ffff:") && host[len("::ffff:"):] == "127.0.0.1" {
				return true
			}
			return false
		}
		for i := 0; i < len(rest); i++ {
			if rest[i] == '/' || rest[i] == ':' {
				rest = rest[:i]
				break
			}
		}
		return rest == "127.0.0.1" || rest == "localhost"
	}
	return false
}

type SubscriptionHandler struct {
	subSvc service.SubscriptionServiceInterface
}

func NewSubscriptionHandler(subSvc service.SubscriptionServiceInterface) *SubscriptionHandler {
	return &SubscriptionHandler{subSvc: subSvc}
}

func (h *SubscriptionHandler) ListUserSubscriptions(c *gin.Context) {
	userID := c.GetString(middleware.ContextUserID)
	if userID == "" {
		c.JSON(http.StatusUnauthorized, gin.H{"code": 401, "message": "missing auth"})
		return
	}
	// Legacy contract (design §4.1): when the caller omits `product`, only
	// kaya-membership subscriptions are returned — a coding-plan row must
	// never leak into the old member-facing list. `product=all` is the
	// explicit multi-product view reserved for future consoles.
	product := c.Query("product")
	var (
		subs []service.SubscriptionView
		err  error
	)
	if product == "" {
		subs, err = h.subSvc.ListUserSubscriptions(c.Request.Context(), userID)
	} else {
		subs, err = h.subSvc.ListUserSubscriptionsByProduct(c.Request.Context(), userID, product)
	}
	if err != nil {
		log.Printf("list subscriptions error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to list subscriptions"})
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": subs})
}

func (h *SubscriptionHandler) CreateSubscription(c *gin.Context) {
	var req struct {
		PlanID    string  `json:"plan_id" binding:"required"`
		ExpiresAt *string `json:"expires_at"` // accepted for backward compat; ignored by the service
	}
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return
	}

	userID := c.GetString(middleware.ContextUserID)
	if userID == "" {
		c.JSON(http.StatusUnauthorized, gin.H{"code": 401, "message": "missing auth"})
		return
	}

	var expiresAt *time.Time
	if req.ExpiresAt != nil {
		t, err := time.Parse(time.RFC3339, *req.ExpiresAt)
		if err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid expires_at format, use RFC3339"})
			return
		}
		expiresAt = &t
	}

	sub, err := h.subSvc.Create(c.Request.Context(), userID, req.PlanID, expiresAt)
	if err != nil {
		// Map known service sentinels to HTTP codes; everything else is
		// treated as internal and surfaces only as a generic 500.
		switch {
		case errors.Is(err, service.ErrPlanNotFound):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "plan not found"})
			return
		case errors.Is(err, service.ErrPlanInactive):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "plan is inactive"})
			return
		case errors.Is(err, service.ErrPaidPlanForbidden):
			c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "paid plans require payment, cannot self-subscribe"})
			return
		case errors.Is(err, service.ErrSelfServiceProductForbidden):
			// Task 10: self-serve subscribe is kaya-membership-only;
			// coding-plan subscriptions come through the paid order pipeline.
			c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "this product must be purchased through the order pipeline"})
			return
		case errors.Is(err, service.ErrPlanNotAcceptingNew):
			c.JSON(http.StatusConflict, gin.H{"code": 409, "message": "plan is not accepting new subscriptions"})
			return
		case errors.Is(err, service.ErrUserHasActiveSub), errors.Is(err, service.ErrSubscriptionExists):
			c.JSON(http.StatusConflict, gin.H{"code": 409, "message": "user already has an active subscription"})
			return
		default:
			log.Printf("create subscription error: %v", err)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to create subscription"})
			return
		}
	}

	c.JSON(http.StatusCreated, gin.H{"code": 0, "data": sub})
}

func (h *SubscriptionHandler) CancelSubscription(c *gin.Context) {
	id := c.Param("id")
	userID := c.GetString(middleware.ContextUserID)
	if userID == "" {
		c.JSON(http.StatusUnauthorized, gin.H{"code": 401, "message": "missing auth"})
		return
	}

	if err := h.subSvc.Cancel(c.Request.Context(), id, userID); err != nil {
		// Service intentionally returns ErrSubscriptionNotFound for both
		// missing and not-owned-by-caller; surface that as 404.
		switch {
		case errors.Is(err, service.ErrSubscriptionNotFound):
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "subscription not found"})
			return
		case errors.Is(err, service.ErrAlreadyCancelled):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "already cancelled"})
			return
		case errors.Is(err, service.ErrSubscriptionAutoRenewActive):
			// M2: the channel would keep billing after a local-only flip —
			// send the caller to the channel-aware cancel endpoint.
			c.JSON(http.StatusConflict, gin.H{"code": 409, "message": service.ErrSubscriptionAutoRenewActive.Error()})
			return
		default:
			log.Printf("cancel subscription error: %v", err)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to cancel subscription"})
			return
		}
	}

	c.JSON(http.StatusOK, gin.H{"code": 0, "message": "cancelled"})
}

type adminPlanService interface {
	service.PlanServiceInterface
	ValidateApps(ctx context.Context, apps []string) error
}

type PlanHandler struct {
	planSvc  adminPlanService
	appRepo  AppRepoInterface
	quoteSvc QuoteLookup
}

// adminActorID returns the audit-log attribution string for the
// authenticated internal-app caller: "admin:<appID>". The
// InternalAppAuth middleware has already verified the X-App-ID +
// X-App-Secret pair and stored the *model.App at middleware.ContextApp,
// so reading it here is safe (panic if absent is the same blast radius
// as the rest of the admin group — the middleware guarantees the value).
//
// We deliberately thread the appID (not the user) into the audit log:
// the /admin/* endpoints are internal-service-to-service calls, not
// user-initiated, so the relevant attribution is "which admin app did
// this" rather than "which user clicked the button". Returns
// "admin:unknown" if the context key is somehow missing (defensive —
// the middleware would have aborted the request before reaching here).
func adminActorID(c *gin.Context) string {
	if v, ok := c.Get(middleware.ContextApp); ok {
		if app, ok := v.(*model.App); ok && app != nil && app.AppID != "" {
			return "admin:" + app.AppID
		}
	}
	return "admin:unknown"
}

// rejectForeignPlanApps enforces per-app isolation on plan management:
// every entry in apps must be the caller's own app id. Plans are shared
// global rows — any app listed in plan.apps surfaces that plan to its
// users, and price / accepting_new_subscriptions changes take effect
// platform-wide. Without this check any one app secret could reprice or
// close another app's plans. Writes the 403 response and returns false on
// violation.
func rejectForeignPlanApps(c *gin.Context, apps []string) bool {
	caller := callerAppID(c)
	for _, a := range apps {
		if a != caller {
			log.Printf("plan authz: caller %q tried to manage plan referencing app %q", caller, a)
			c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "plans may only reference the caller's own app"})
			return false
		}
	}
	return true
}

// QuoteLookup is the subset of QuoteService the handler uses. Defined here so
// handler tests can plug in a fake without standing up the full service stack.
type QuoteLookup interface {
	Get(ctx context.Context, appID, planID, userID string) (*model.Quote, error)
}

type createPlanRequest struct {
	ID                        string   `json:"id"`
	Name                      string   `json:"name"`
	Price                     float64  `json:"price"`
	IntervalDays              int      `json:"interval_days"`
	Apps                      []string `json:"apps"`
	Currency                  *string  `json:"currency"`
	IsListed                  *bool    `json:"is_listed"`
	AcceptingNewSubscriptions *bool    `json:"accepting_new_subscriptions"`
	TrialDays                 int      `json:"trial_days"`
	Description               *string  `json:"description"`
	DisplayOrder              int      `json:"display_order"`
	IsActive                  *bool    `json:"is_active"`
}

type updatePlanRequest struct {
	Name                      *string   `json:"name"`
	Price                     *float64  `json:"price"`
	IntervalDays              *int      `json:"interval_days"`
	Apps                      *[]string `json:"apps"`
	Currency                  *string   `json:"currency"`
	IsListed                  *bool     `json:"is_listed"`
	AcceptingNewSubscriptions *bool     `json:"accepting_new_subscriptions"`
	TrialDays                 *int      `json:"trial_days"`
	Description               **string  `json:"description"`
	DisplayOrder              *int      `json:"display_order"`
	IsActive                  *bool     `json:"is_active"`
}

func decodeAdminPlanRequest(c *gin.Context, dst any) bool {
	body, err := c.GetRawData()
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return false
	}

	var raw map[string]json.RawMessage
	if err := json.Unmarshal(body, &raw); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return false
	}
	if _, present := raw["is_default"]; present {
		c.JSON(http.StatusBadRequest, gin.H{
			"code":    400,
			"message": "is_default is no longer supported; use plan selection logic in BFF",
		})
		return false
	}
	if err := json.Unmarshal(body, dst); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return false
	}
	// encoding/json decodes both an absent **string field and an explicit null
	// to a nil outer pointer. Preserve explicit null for PATCH so UpdatePlan can
	// distinguish it from an omitted description.
	if req, ok := dst.(*updatePlanRequest); ok {
		if _, present := raw["description"]; present && req.Description == nil {
			req.Description = new(*string)
		}
	}
	return true
}

func validatePlanName(name string) (string, error) {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" {
		return "", errors.New("name must not be empty")
	}
	return trimmed, nil
}

// maxPlanDays caps interval_days/trial_days at 100 年。下游把天数换算成
// time.Duration(int64 纳秒):int32 上限的天数换算后溢出回绕成负时长,
// 36500 天换算后约 3.15e18 ns,仍在 int64 内且超出任何真实套餐语义。
const maxPlanDays = 36500

func isSupportedPlanCurrency(currency string) bool {
	switch currency {
	case "", "CNY", "USD", "EUR":
		return true
	default:
		return false
	}
}

func (h *PlanHandler) validatePlanApps(c *gin.Context, apps []string) bool {
	if err := h.planSvc.ValidateApps(c.Request.Context(), apps); err != nil {
		if errors.Is(err, service.ErrInvalidAppID) {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": err.Error()})
			return false
		}
		log.Printf("validate plan apps error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to validate plan apps"})
		return false
	}
	return true
}

func NewPlanHandler(planSvc adminPlanService, appRepo AppRepoInterface, quoteSvc QuoteLookup) *PlanHandler {
	return &PlanHandler{planSvc: planSvc, appRepo: appRepo, quoteSvc: quoteSvc}
}

func (h *PlanHandler) ListPlans(c *gin.Context) {
	plans, err := h.planSvc.ListPlans(c.Request.Context())
	if err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to list plans"})
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": plans})
}

func (h *PlanHandler) GetPlan(c *gin.Context) {
	id := c.Param("id")
	plan, err := h.planSvc.GetPlan(c.Request.Context(), id)
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "plan not found"})
		return
	}
	if err != nil {
		log.Printf("get plan error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load plan"})
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": plan})
}

func (h *PlanHandler) CreatePlan(c *gin.Context) {
	var req createPlanRequest
	if !decodeAdminPlanRequest(c, &req) {
		return
	}
	if req.ID == "" {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return
	}
	var err error
	if req.Name, err = validatePlanName(req.Name); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": err.Error()})
		return
	}
	if req.Price < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "price must be non-negative"})
		return
	}
	if req.IntervalDays < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "interval_days must be non-negative"})
		return
	}
	if req.IntervalDays > maxPlanDays {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "interval_days must not exceed 36500 (100 years)"})
		return
	}
	if req.TrialDays < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "trial_days must be non-negative"})
		return
	}
	if req.TrialDays > maxPlanDays {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "trial_days must not exceed 36500 (100 years)"})
		return
	}
	if req.Currency != nil && !isSupportedPlanCurrency(*req.Currency) {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "currency must be one of CNY/USD/EUR"})
		return
	}
	if !rejectForeignPlanApps(c, req.Apps) {
		return
	}
	if !h.validatePlanApps(c, req.Apps) {
		return
	}

	currency := "CNY"
	if req.Currency != nil && *req.Currency != "" {
		currency = *req.Currency
	}
	isListed := true
	if req.IsListed != nil {
		isListed = *req.IsListed
	}
	acceptingNewSubscriptions := true
	if req.AcceptingNewSubscriptions != nil {
		acceptingNewSubscriptions = *req.AcceptingNewSubscriptions
	}
	isActive := true
	if req.IsActive != nil {
		isActive = *req.IsActive
	}

	plan := &model.Plan{
		ID:                        req.ID,
		Name:                      req.Name,
		Price:                     req.Price,
		IntervalDays:              req.IntervalDays,
		Apps:                      pq.StringArray(req.Apps),
		IsActive:                  isActive,
		IsListed:                  isListed,
		AcceptingNewSubscriptions: acceptingNewSubscriptions,
		Currency:                  currency,
		TrialDays:                 req.TrialDays,
		Description:               req.Description,
		DisplayOrder:              req.DisplayOrder,
	}
	if err := h.planSvc.CreatePlan(c.Request.Context(), plan, adminActorID(c)); err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to create plan"})
		return
	}

	c.JSON(http.StatusCreated, gin.H{"code": 0, "data": plan})
}

func (h *PlanHandler) UpdatePlan(c *gin.Context) {
	var req updatePlanRequest
	if !decodeAdminPlanRequest(c, &req) {
		return
	}
	var normalizedName string
	if req.Name != nil {
		var err error
		normalizedName, err = validatePlanName(*req.Name)
		if err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": err.Error()})
			return
		}
	}
	if req.Price != nil && *req.Price < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "price must be non-negative"})
		return
	}
	if req.IntervalDays != nil && *req.IntervalDays < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "interval_days must be non-negative"})
		return
	}
	if req.IntervalDays != nil && *req.IntervalDays > maxPlanDays {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "interval_days must not exceed 36500 (100 years)"})
		return
	}
	if req.TrialDays != nil && *req.TrialDays < 0 {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "trial_days must be non-negative"})
		return
	}
	if req.TrialDays != nil && *req.TrialDays > maxPlanDays {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "trial_days must not exceed 36500 (100 years)"})
		return
	}
	if req.Currency != nil && !isSupportedPlanCurrency(*req.Currency) {
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "currency must be one of CNY/USD/EUR"})
		return
	}
	if req.Apps != nil && !rejectForeignPlanApps(c, *req.Apps) {
		return
	}
	if req.Apps != nil && !h.validatePlanApps(c, *req.Apps) {
		return
	}

	id := c.Param("id")
	plan, err := h.planSvc.GetPlan(c.Request.Context(), id)
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "plan not found"})
		return
	}
	if err != nil {
		log.Printf("update plan lookup error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load plan"})
		return
	}
	// The existing plan must also belong to the caller — otherwise an app
	// could hijack another app's plan by patching it in place.
	if !rejectForeignPlanApps(c, []string(plan.Apps)) {
		return
	}

	if req.Name != nil {
		plan.Name = normalizedName
	}
	if req.Price != nil {
		plan.Price = *req.Price
	}
	if req.IntervalDays != nil {
		plan.IntervalDays = *req.IntervalDays
	}
	if req.Apps != nil {
		plan.Apps = pq.StringArray(*req.Apps)
	}
	if req.Currency != nil && *req.Currency != "" {
		plan.Currency = *req.Currency
	}
	if req.IsListed != nil {
		plan.IsListed = *req.IsListed
	}
	if req.AcceptingNewSubscriptions != nil {
		plan.AcceptingNewSubscriptions = *req.AcceptingNewSubscriptions
	}
	if req.TrialDays != nil {
		plan.TrialDays = *req.TrialDays
	}
	if req.Description != nil {
		if *req.Description == nil {
			plan.Description = nil
		} else {
			plan.Description = *req.Description
		}
	}
	if req.DisplayOrder != nil {
		plan.DisplayOrder = *req.DisplayOrder
	}
	if req.IsActive != nil {
		plan.IsActive = *req.IsActive
	}

	if err := h.planSvc.UpdatePlan(c.Request.Context(), plan, adminActorID(c)); err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to update plan"})
		return
	}

	c.JSON(http.StatusOK, gin.H{"code": 0, "data": plan})
}

func (h *PlanHandler) DeletePlan(c *gin.Context) {
	id := c.Param("id")
	// Ownership check before delete: plans are shared global rows, so an app
	// may only delete plans that reference itself alone. The load doubles as
	// the existence check (404 before any delete attempt).
	plan, err := h.planSvc.GetPlan(c.Request.Context(), id)
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "plan not found"})
		return
	}
	if err != nil {
		log.Printf("delete plan lookup error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load plan"})
		return
	}
	if plan == nil {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "plan not found"})
		return
	}
	if !rejectForeignPlanApps(c, []string(plan.Apps)) {
		return
	}
	if err := h.planSvc.DeletePlan(c.Request.Context(), id, adminActorID(c)); err != nil {
		// Postgres returns SQLSTATE 23503 when a FK reference prevents the
		// delete; surface that as a 409 Conflict with a clear message.
		if isFKViolation(err) {
			c.JSON(http.StatusConflict, gin.H{"code": 409, "message": "plan is in use by existing subscriptions"})
			return
		}
		log.Printf("delete plan error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to delete plan"})
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "message": "deleted"})
}

// isFKViolation returns true for lib/pq *pq.Error whose SQLSTATE is 23503
// (foreign_key_violation). Used by DeletePlan to map DB-level errors to a
// meaningful HTTP status code.
func isFKViolation(err error) bool {
	var pqErr *pq.Error
	if errors.As(err, &pqErr) {
		return pqErr.Code == "23503"
	}
	return false
}

// GetAppPlans handles GET /apps/:id/plans. It is intentionally unauthenticated
// — plan IDs and prices are already public (the marketing page needs them).
// The handler loads the app to read apps.config.payment_providers for the
// per-channel provider IDs and cycle summary, then assembles a PublicPlan
// per active plan.
func (h *PlanHandler) GetAppPlans(c *gin.Context) {
	appID := c.Param("id")
	app, err := h.appRepo.FindByID(c.Request.Context(), appID)
	if errors.Is(err, sql.ErrNoRows) {
		c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		return
	}
	if err != nil {
		log.Printf("get app error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to load app"})
		return
	}

	plans, err := h.planSvc.FindByApp(c.Request.Context(), appID)
	if err != nil {
		log.Printf("list plans by app error: %v", err)
		c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to list plans"})
		return
	}

	var cfg model.AppConfig
	if len(app.Config) > 0 {
		if err := json.Unmarshal(app.Config, &cfg); err != nil {
			log.Printf("decode app config: %v", err)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to decode app config"})
			return
		}
	}

	out := make([]model.PublicPlan, 0, len(plans))
	for _, p := range plans {
		out = append(out, buildPublicPlan(p, cfg))
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": out})
}

// buildPublicPlan assembles a PublicPlan DTO from the canonical Plan row and
// the app's typed config. Resolves provider_ids for every configured channel
// and delegates cycle resolution to model.ResolveCycle for PublicPlan only.
// QuoteService inlines its own plan-based cycle configuration.
func buildPublicPlan(p model.Plan, cfg model.AppConfig) model.PublicPlan {
	out := model.PublicPlan{
		ID:   p.ID,
		Name: p.Name,
		// ApplyPlanAmountOverride mirrors the override hook in
		// QuoteService.Get() and PaymentService.eligibilityAndInsertOrderTx:
		// the marketing catalog response reflects the same override so the
		// FE pricing cards display test amounts in dev/staging without
		// requiring a separate FE-side env switch. See
		// internal/service/price_override.go for the env contract.
		// Currency is preserved from plans.currency; only the numeric
		// amount changes.
		Price:        service.ApplyPlanAmountOverride(p.ID, p.Price),
		IntervalDays: p.IntervalDays,
		ProductCode:  p.ProductCode,
		Currency:     p.Currency,
		TrialDays:    p.TrialDays,
		Description:  p.Description,
		Apps:         []string(p.Apps),
		DisplayOrder: p.DisplayOrder,
		IsListed:     p.IsListed,
		ProviderIDs:  map[string]string{},
	}
	if cfg.PaymentProviders != nil {
		if pp := cfg.PaymentProviders.Paypal; pp != nil {
			if pc, ok := pp.Plans[p.ID]; ok && pc.PlanID != "" {
				out.ProviderIDs["paypal"] = pc.PlanID
			}
		}
		// WeChat Pay: surface the plan→product mapping under
		// provider_ids["wechat_pay"] so the BFF's wechatProvider.isConfigured()
		// can flip to true and PricingSection renders the 微信支付 option.
		// The actual UnifiedOrder routing against PlanMapping is still
		// deferred (M8 / design doc 2026-07-15 line 28), but the BFF only
		// reads provider_ids for *display* — mock-mode mock.UnifiedOrder
		// ignores the product code entirely, so a non-empty entry here is
		// sufficient to unlock the cn-staging demo path.
		if wp := cfg.PaymentProviders.WeChatPay; wp != nil {
			if pc, ok := wp.PlanMapping[p.ID]; ok && pc != "" {
				out.ProviderIDs["wechat_pay"] = pc
			}
		}
	}
	// Authoritative cycle = PayPal's per-plan entry when present; nil when
	// PayPal is unconfigured for this plan (the marketing page renders
	// cycle:null in that case so callers don't infer a fake cycle).
	if cfg.PaymentProviders != nil && cfg.PaymentProviders.Paypal != nil {
		if _, ok := cfg.PaymentProviders.Paypal.Plans[p.ID]; ok {
			cycle := model.ResolveCycle(cfg, p.ID, p.IntervalDays)
			out.Cycle = &model.CycleSummary{
				TrialDays:        cycle.TrialDays,
				BillingCycleDays: cycle.BillingCycleDays,
			}
		}
	}
	return out
}

// PostQuote handles POST /apps/:id/quote. JWT-authenticated (mounted in
// router.go). The user_id is read from the JWT context for future audit
// logging; the handler does not gate on subscription status — that's the
// orders endpoint's job.
//
// The JWT-derived app_id is intentionally NOT compared to the URL :id path
// parameter. Quote calls are scoped to one app, but a single user may hold
// JWTs for multiple apps; the URL always wins because the BFF is the source
// of truth for which app is asking. Caller errors here are the BFF's, not
// the end user's.
func (h *PlanHandler) PostQuote(c *gin.Context) {
	appID := c.Param("id")
	var req struct {
		PlanID string `json:"plan_id" binding:"required"`
	}
	if err := c.ShouldBindJSON(&req); err != nil {
		log.Printf("quote bind error: %v", err)
		c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "invalid request body"})
		return
	}

	userID := c.GetString(middleware.ContextUserID)
	if userID == "" {
		// Defensive: the route is mounted with JWTAuth so this should be
		// impossible today, but a future re-mount or middleware reorder
		// must not silently let /quote fire with an empty user_id —
		// quoteSvc.Get would then INSERT a quote row tied to no user.
		c.JSON(http.StatusUnauthorized, gin.H{"code": 401, "message": "missing user identity"})
		return
	}
	quote, err := h.quoteSvc.Get(c.Request.Context(), appID, req.PlanID, userID)
	if err != nil {
		switch {
		case errors.Is(err, service.ErrPlanNotFound):
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "plan not found"})
		case errors.Is(err, service.ErrPlanInactive):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "plan is inactive"})
		case errors.Is(err, service.ErrPlanAppMismatch):
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "plan does not include this app"})
		case errors.Is(err, service.ErrPlanNotPurchasable):
			// Task 10: coding-plan plan without payment/benefit configuration
			// is a draft — not quotable (设计 §4.3).
			c.JSON(http.StatusBadRequest, gin.H{"code": 400, "message": "plan is not purchasable: no payment configuration"})
		case errors.Is(err, service.ErrAppInactive):
			c.JSON(http.StatusForbidden, gin.H{"code": 403, "message": "app is disabled"})
		case errors.Is(err, service.ErrAppNotFound):
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "app not found"})
		default:
			log.Printf("quote error: %v", err)
			c.JSON(http.StatusInternalServerError, gin.H{"code": 500, "message": "failed to compute quote"})
		}
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": quote})
}
