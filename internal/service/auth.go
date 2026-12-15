package service

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/yunhou/users/internal/analytics"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/repo"
)

func GenerateUUID() string {
	return uuid.New().String()
}

// refreshTokenReader is a package-level indirection for rand.Read.
// Tests can override it (via refreshTokenReader = failingReader) to
// drive the error path without touching the system entropy source.
var refreshTokenReader = rand.Read

func GenerateRefreshToken() (string, error) {
	b := make([]byte, 32)
	if _, err := refreshTokenReader(b); err != nil {
		return "", fmt.Errorf("generate refresh token: %w", err)
	}
	return hex.EncodeToString(b), nil
}

func hashToken(token string) string {
	h := sha256.Sum256([]byte(token))
	return hex.EncodeToString(h[:])
}

// AuthService handles simplified login with provider tokens.
type AuthService struct {
	userRepo     repo.UserRepo
	identityRepo repo.SocialIdentityRepo
	planRepo     repo.PlanRepo
	subRepo      repo.SubscriptionRepo
	sessionRepo  repo.SessionRepo
	appRepo      repo.AppRepo
	tokenSvc     *TokenService
	// analytics is the M2 PostHog emitter (signup_completed /
	// trial_started). Nil-safe: unwired services emit nothing.
	analytics   AnalyticsEmitter
	ensureTrial func(context.Context, string) error
}

// SetTrialEntitlement wires the subscription-to-model grant only when the
// inference gateway is enabled. Login and refresh retry the idempotent grant.
func (s *AuthService) SetTrialEntitlement(ensure func(context.Context, string) error) {
	s.ensureTrial = ensure
}

// AnalyticsEmitter is the narrow consumption-point surface for analytics
// events (repo idiom, cf. paddleClient). *analytics.Emitter satisfies it;
// tests inject a recording fake.
type AnalyticsEmitter interface {
	Capture(evt analytics.Event)
	Environment() string
}

// SetAnalytics wires the analytics emitter after construction (main.go
// builds it from POSTHOG_* config; empty token = disabled emitter).
func (s *AuthService) SetAnalytics(a AnalyticsEmitter) {
	s.analytics = a
}

func NewAuthService(
	userRepo repo.UserRepo,
	identityRepo repo.SocialIdentityRepo,
	planRepo repo.PlanRepo,
	subRepo repo.SubscriptionRepo,
	sessionRepo repo.SessionRepo,
	appRepo repo.AppRepo,
	tokenSvc *TokenService,
) *AuthService {
	return &AuthService{
		userRepo:     userRepo,
		identityRepo: identityRepo,
		planRepo:     planRepo,
		subRepo:      subRepo,
		sessionRepo:  sessionRepo,
		appRepo:      appRepo,
		tokenSvc:     tokenSvc,
	}
}

// peekSubscription returns the user's status='active' subscription
// along with a now-relative boolean indicating whether the row has
// already passed its expires_at. The expiry flag uses the same
// reference time as the caller (typically resolvePlanForTokenIssuance-
// WithPlan) so the decision agrees with the rest of the auth response.
//
// peekSubscription does NOT raise an error for an expired row — the
// decision of whether an expired subscription blocks login or merely
// downgrades the response is the caller's. The historical
// `findUsableSubscription` returned ErrSubscriptionExpired and
// propagated it all the way to the OAuth callback's redirect, which
// kicked the user back to /auth/login with a banner — a coupling
// between identity and ability that the user rejected on 2026-07-23.
// The split between authentication (who you are) and subscription
// enforcement (what you can do) lives here: peek is pure-read; the
// policy is up to the caller.
func (s *AuthService) peekSubscription(ctx context.Context, userID string, now time.Time) (*model.Subscription, bool, error) {
	sub, err := s.subRepo.FindActiveByUserID(ctx, userID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, false, nil
		}
		return nil, false, fmt.Errorf("get subscription: %w", err)
	}
	return sub, isExpiredAt(sub, now), nil
}

// isExpiredAt reports whether the subscription's expires_at is in the
// past relative to now. NULL expires_at means "never expires" — see
// TestPeekSubscription's NULL branch for the lock-down.
func isExpiredAt(sub *model.Subscription, now time.Time) bool {
	return sub != nil && sub.ExpiresAt != nil && !sub.ExpiresAt.After(now)
}

type ProviderUserInfo struct {
	Provider    string
	ProviderUID string
	Email       string
	Nickname    string
	AvatarURL   string
}

// LoginWithProfileRequest is the input for AuthService.LoginWithProfile:
// identity binding uses a pre-fetched ProviderUserInfo instead of re-calling
// the provider's userinfo API. Used by /auth/github/callback after the
// handler has already exchanged the code and fetched the profile once.
type LoginWithProfileRequest struct {
	Profile *ProviderUserInfo
	AppID   string
}

// TestLoginRequest is the body for POST /test/login. Dev-only — gated by
// PAYPAL_L3_E2E_MODE=1. L3 Playwright suite uses this to mint a real JWT
// against a locally-running backend that has its GitHub OAuth verifier
// wired to api.github.com (which 401s on fake tokens).
type TestLoginRequest struct {
	Email  string `json:"email" binding:"required"`
	AppID  string `json:"app_id" binding:"required"`
	PlanID string `json:"-"`
}

// AccessState is shared by login and refresh and mirrored under subscription.
type AccessState struct {
	Plan                  string     `json:"plan"`
	Status                string     `json:"status"`
	HasAccess             bool       `json:"has_access"`
	TrialExpiresAt        *time.Time `json:"trial_expires_at"`
	SubscriptionExpiresAt *time.Time `json:"subscription_expires_at"`
}

func accessState(id string, allowed bool, expiry *time.Time, now time.Time) AccessState {
	state := AccessState{Plan: id, HasAccess: allowed, Status: "inactive"}
	if id == trialPlanID {
		state.TrialExpiresAt = expiry
	} else if id != "" && id != "free" {
		state.SubscriptionExpiresAt = expiry
	}
	if allowed {
		state.Status = "active"
	} else if expiry != nil && !expiry.After(now) {
		state.Status = "expired"
	}
	return state
}

type LoginResponse struct {
	AccessState
	AccessToken  string            `json:"access_token"`
	RefreshToken string            `json:"refresh_token"`
	User         UserInfo          `json:"user"`
	Subscription *SubscriptionInfo `json:"subscription"`
}

type UserInfo struct {
	ID        string  `json:"id"`
	Nickname  *string `json:"nickname,omitempty"`
	Email     *string `json:"email,omitempty"`
	AvatarURL *string `json:"avatar_url,omitempty"`
}

type SubscriptionInfo struct {
	Plan                  string     `json:"plan"`
	Status                string     `json:"status"`
	TrialExpiresAt        *time.Time `json:"trial_expires_at"`
	SubscriptionExpiresAt *time.Time `json:"subscription_expires_at"`
	PlanID                string     `json:"plan_id"`
	PlanName              string     `json:"plan_name"`
	HasAccess             bool       `json:"has_access"`
	ExpiresAt             *time.Time `json:"expires_at"`
	IsAcceptingNew        bool       `json:"is_accepting_new"`
	// Channel / AutoRenew mirror the subscription row (M1): paddle/paypal/
	// wechat_pay, NULL (omitted) for non-channel subs; auto_renew is true
	// only while the channel bills the buyer automatically. Purely additive.
	Channel   *string `json:"channel,omitempty"`
	AutoRenew bool    `json:"auto_renew"`
}

// LoginWithProfile is the Login flow that accepts a pre-fetched
// ProviderUserInfo instead of re-calling the provider userinfo API.
// Used by /auth/github/callback after the handler has already exchanged
// the code and fetched the profile — the callback only does a single
// upstream /user round-trip.
func (s *AuthService) LoginWithProfile(ctx context.Context, req LoginWithProfileRequest) (*LoginResponse, error) {
	if req.Profile == nil {
		return nil, errors.New("nil profile")
	}
	providerUser := req.Profile
	appID := req.AppID

	// 1. Verify the requested app exists and is active before issuing tokens.
	//    Without this, a user could log in for a disabled or unknown app and
	//    still receive a signed access token with that app_id in the audience.
	app, err := s.appRepo.FindByID(ctx, appID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrAppNotFound
		}
		return nil, fmt.Errorf("find app: %w", err)
	}
	if !app.IsActive {
		return nil, ErrAppInactive
	}

	// 2. Find or create user + identity
	user, isNew, err := s.getOrCreateUser(ctx, providerUser)
	if err != nil {
		return nil, fmt.Errorf("get or create user: %w", err)
	}

	// 3. Enforce account status. A suspended or deleted user must not be able
	//    to mint fresh tokens even if they still hold an active subscription.
	if user.Status == "suspended" {
		return nil, ErrUserSuspended
	}
	if user.Status == "deleted" {
		return nil, ErrUserDeleted
	}

	// 4. Resolve the identity for this login so the response reflects the
	//    email of the provider the user just signed in with. We deliberately
	//    do NOT fall back to other identities — a Google-linked email should
	//    not leak into a GitHub login response. If the matching identity has
	//    no email, leave user.Email nil; the response's omitempty handles it.
	identities, err := s.identityRepo.ListByUserID(ctx, user.ID)
	if err == nil {
		for i := range identities {
			if identities[i].Provider == providerUser.Provider &&
				identities[i].ProviderUID == providerUser.ProviderUID {
				user.Email = identities[i].Email
				break
			}
		}
	}

	// 5. Plan + access + token issuance via the shared tail so the
	// GitHub flow and /test/login are byte-for-byte identical at the
	// bottom. The historical call to findUsableSubscription here was
	// deliberately thrown away (_ = sub); its only purpose was to
	// translate expired subscriptions into a login error and bounce
	// the user to /auth/login. The cn-staging 2026-07-23 incident
	// proved that conflation wrong — login and subscription are
	// independent concerns, so peekSubscription is invoked inside
	// issueTokensForUser only.
	resp, err := s.issueTokensForUser(ctx, user, appID, nil)
	if err != nil {
		return nil, err
	}

	// M2 analytics: signup_completed fires only for a brand-new user on
	// the intl (github / google) surface — wechat logins are cn and never emit.
	// Emission is fire-and-forget and follows successful issuance so a
	// failed login never records a signup.
	if isNew && isIntlAuthProvider(providerUser.Provider) {
		s.emitSignupCompleted(user.ID, appID, providerUser.Provider)
	}
	return resp, nil
}

// IdentityEmailLister is the minimal slice of SocialIdentityRepo needed
// to hydrate a user's display email from their linked social identities.
type IdentityEmailLister interface {
	ListByUserID(ctx context.Context, userID string) ([]model.SocialIdentity, error)
}

// HydrateUserEmail resolves a non-empty, trimmed display email without
// mutating existing user structs. Because the `users` table does not store
// an email column, RefreshToken and GetProfile fall back best-effort to
// `social_identities` when `existing` is nil or blank.
func HydrateUserEmail(ctx context.Context, existing *string, userID string, lister IdentityEmailLister, logContext string) *string {
	if existing != nil {
		if trimmed := strings.TrimSpace(*existing); trimmed != "" {
			return &trimmed
		}
	}
	if lister == nil || userID == "" {
		return nil
	}
	identities, err := lister.ListByUserID(ctx, userID)
	if err != nil {
		log.Printf("%s: list identities for user %s: %v", logContext, userID, err)
		return nil
	}
	for i := range identities {
		if identities[i].Email == nil {
			continue
		}
		if trimmed := strings.TrimSpace(*identities[i].Email); trimmed != "" {
			return &trimmed
		}
	}
	return nil
}

// isIntlAuthProvider reports whether the OAuth provider belongs to the
// international surface (github / google). WeChat is cn-only and never
// emits intl PostHog events.
func isIntlAuthProvider(provider string) bool {
	return provider == "github" || provider == "google"
}

// emitSignupCompleted captures the M2 signup_completed event. Nil-safe.
func (s *AuthService) emitSignupCompleted(userID, appID, provider string) {
	if s.analytics == nil {
		return
	}
	s.analytics.Capture(analytics.Event{
		Name:       "signup_completed",
		DistinctID: userID,
		UUID:       analytics.EventUUID("signup:" + userID),
		Timestamp:  time.Now(),
		Properties: map[string]any{
			"region":        "intl",
			"auth_provider": provider,
			"app_id":        appID,
			"environment":   s.analytics.Environment(),
		},
	})
}

// getOrCreateUser resolves the login to a user row, creating one on the
// first-ever login. isNew reports whether this call created the user —
// it drives the trial grant and the M2 signup_completed event; the
// existing-identity and duplicate-key race branches report false.
func (s *AuthService) getOrCreateUser(ctx context.Context, info *ProviderUserInfo) (*model.User, bool, error) {
	// 1. Identity already exists? Bind to that user.
	existing, err := s.identityRepo.FindByProviderUID(ctx, info.Provider, info.ProviderUID)
	if err == nil && existing != nil {
		u, err := s.userRepo.FindByID(ctx, existing.UserID)
		return u, false, err
	}

	// 2. Resolve the target user: either by email-merge (if a verified
	//    identity is bound to that email already) or as a new account.
	userID, isNew, err := s.resolveOrCreateUser(ctx, info)
	if err != nil {
		return nil, false, fmt.Errorf("resolve user: %w", err)
	}

	// 3. Bind the new social identity. If another concurrent request
	//    raced us and inserted the same (provider, provider_uid) first,
	//    the duplicate-key handler resolves to that winner instead of
	//    leaving a second user row orphaned.
	identity := &model.SocialIdentity{
		ID:          GenerateUUID(),
		UserID:      userID,
		Provider:    info.Provider,
		ProviderUID: info.ProviderUID,
		Email:       &info.Email,
	}
	if err := s.identityRepo.Create(ctx, identity); err != nil {
		if isDuplicateKey(err) {
			// Another caller created the identity first. Resolve to
			// that winner; if we created a user in step 2 in this
			// race, it's now an orphan — but the unique constraint
			// on (provider, provider_uid) ensures no two callers can
			// each end up with their own binding.
			winner, retryErr := s.identityRepo.FindByProviderUID(ctx, info.Provider, info.ProviderUID)
			if retryErr == nil && winner != nil {
				u, err := s.userRepo.FindByID(ctx, winner.UserID)
				return u, false, err
			}
			// If we created a brand-new user in step 2 and lost the
			// race, the orphan row is harmless (no identities bound
			// to it) but we still want to surface a usable user.
			// Orphan cleanup is a sweeper concern.
		}
		return nil, false, fmt.Errorf("create identity: %w", err)
	}

	// 4. First-ever login: best-effort grant of the free trial. Grant
	//    failures never block login — subscription is a capability
	//    layer, not an identity layer (cn-staging 2026-07-23 incident).
	//    Only the created=true branch grants: email-merge and
	//    existing-identity logins are not new users (spec: 只发新用户).
	if isNew {
		s.grantTrialSubscription(ctx, userID, info.Provider)
	}

	u, err := s.userRepo.FindByID(ctx, userID)
	return u, isNew, err
}

// trialPlanID is the catalog id of the free-trial plan row seeded by
// migration 018_trial_plan.sql. The row is is_active (so has_access
// computes true) but accepting_new_subscriptions=false — the trial can
// only be granted here, never bought.
const trialPlanID = "trial"

// grantTrialSubscription inserts the active trial subscription row for a
// brand-new user. Best-effort by design: every failure is logged and
// swallowed so a catalog hiccup can never bounce a first login. The
// partial unique index idx_subscriptions_user_product_active (migration
// 027, scoped per user+product) turns a concurrent duplicate grant into a
// DB-level no-op (unique violation, logged here).
// There is deliberately no backfill for pre-existing users (spec: 只发新用户).
// provider gates the M2 trial_started event: only the intl (github /
// google) surface emits; wechat/desktop-cn grants stay silent.
func (s *AuthService) grantTrialSubscription(ctx context.Context, userID, provider string) {
	// The grant must outlive the request: a client disconnect mid-login
	// (mobile norm) cancels the request ctx and would silently cost the
	// user their only trial — grants are never retried (spec: 只发新用户).
	// Detach from cancellation, keep a short timeout so a hung DB can't
	// leak a goroutine.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()

	plan, err := s.planRepo.FindByID(ctx, trialPlanID)
	if err != nil {
		log.Printf("trial grant: find plan %q: %v (user %s)", trialPlanID, err, userID)
		return
	}
	if !plan.IsActive {
		log.Printf("trial grant: plan %q is inactive, skipping (user %s)", trialPlanID, userID)
		return
	}
	if plan.TrialDays <= 0 {
		log.Printf("trial grant: plan %q has trial_days=%d, skipping (user %s)", trialPlanID, plan.TrialDays, userID)
		return
	}
	now := time.Now()
	// Clamp before the day→Duration multiply (int64-ns wrap); see
	// maxIntervalDays.
	expiresAt := now.Add(time.Duration(min(plan.TrialDays, maxIntervalDays)) * 24 * time.Hour)
	sub := &model.Subscription{
		ID:     GenerateUUID(),
		UserID: userID,
		PlanID: plan.ID,
		// Trial is a kaya-membership grant (migration 018); the 027
		// trigger would also fill this from the plan row.
		ProductCode: model.ProductKayaMembership,
		Status:      "active",
		StartedAt:   now,
		ExpiresAt:   &expiresAt,
	}
	if err := s.subRepo.Create(ctx, sub); err != nil {
		log.Printf("trial grant: create subscription: %v (user %s)", err, userID)
		return
	}

	// M2 analytics: trial_started only after the row actually exists, and
	// only for the intl (github / google) surface. `source` is deliberately
	// omitted — web vs desktop is unknowable at this layer. Emission is
	// fire-and-forget; a failure can never affect the grant.
	if isIntlAuthProvider(provider) {
		s.emitTrialStarted(userID, plan, sub)
	}
}

// emitTrialStarted captures the M2 trial_started event. Nil-safe.
func (s *AuthService) emitTrialStarted(userID string, plan *model.Plan, sub *model.Subscription) {
	if s.analytics == nil {
		return
	}
	s.analytics.Capture(analytics.Event{
		Name:       "trial_started",
		DistinctID: userID,
		UUID:       analytics.EventUUID("trial:" + sub.ID),
		Timestamp:  time.Now(),
		Properties: map[string]any{
			"region":           "intl",
			"plan_id":          plan.ID,
			"entitlement_type": "trial",
			"trial_days":       plan.TrialDays,
			"environment":      s.analytics.Environment(),
		},
	})
}

// resolveOrCreateUser returns the user_id to bind this login to, plus a
// flag indicating whether a brand-new user row was created. Email-merge
// only fires when we actually have an email to look up; otherwise we
// always create a new user.
//
// Security: identities whose provider_uid carries the dev-only TestLogin
// marker (l3-e2e-...) are excluded from the merge set. Otherwise an
// attacker who can reach the gated /test/login endpoint could
// pre-emptively register a victim's email as a synthetic github identity
// and absorb the victim's real GitHub login into their account on the
// victim's next OAuth round-trip. The TestLogin endpoint stays gated
// behind PAYPAL_L3_E2E_MODE=1 in production; this filter is defence in
// depth in case the env is set by mistake.
func (s *AuthService) resolveOrCreateUser(ctx context.Context, info *ProviderUserInfo) (string, bool, error) {
	if info.Email != "" {
		byEmail, err := s.identityRepo.FindByEmail(ctx, info.Email)
		if err != nil {
			// A lookup failure is NOT "user unknown": treating a transient
			// DB error as no-match would mint a duplicate account for an
			// existing email on the next OAuth login. Propagate instead.
			// (FindByEmail is a slice query — "no rows" is an empty slice
			// with a nil error, never sql.ErrNoRows.)
			return "", false, fmt.Errorf("find identities by email: %w", err)
		}
		for _, ident := range byEmail {
			if isTestIdentityProviderUID(ident.ProviderUID) {
				continue
			}
			return ident.UserID, false, nil
		}
	}
	user := &model.User{
		ID:        GenerateUUID(),
		Nickname:  &info.Nickname,
		AvatarURL: &info.AvatarURL,
		Email:     &info.Email,
		Status:    "active",
	}
	if err := s.userRepo.Create(ctx, user); err != nil {
		return "", false, err
	}
	return user.ID, true, nil
}

// isTestIdentityProviderUID reports whether a social_identities row was
// minted by the dev-only /test/login endpoint. Those rows must never be
// used as merge targets for real OAuth logins.
func isTestIdentityProviderUID(providerUID string) bool {
	return strings.HasPrefix(providerUID, "l3-e2e-")
}

// TestLogin mints a real JWT for an email without going through any
// OAuth provider. Bypasses GitHub/Google entirely — the caller's
// identity is the email itself. Creates the user (no real social
// identity attached) if it doesn't exist; otherwise reuses the
// existing user. Used by the L3 e2e-ui suite (which can't drive
// the real GitHub popup for fake sandbox emails).
func (s *AuthService) TestLogin(ctx context.Context, req TestLoginRequest) (*LoginResponse, error) {
	// Verify the requested app is real + active (mirrors Login's gate).
	app, err := s.appRepo.FindByID(ctx, req.AppID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrAppNotFound
		}
		return nil, fmt.Errorf("find app: %w", err)
	}
	if !app.IsActive {
		return nil, ErrAppInactive
	}

	var requestedPlan *model.Plan
	if req.PlanID != "" {
		requestedPlan, err = s.planRepo.FindByID(ctx, req.PlanID)
		if err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return nil, ErrPlanNotFound
			}
			return nil, fmt.Errorf("find plan: %w", err)
		}
		if !requestedPlan.IsActive {
			return nil, ErrPlanInactive
		}
		if !requestedPlan.AcceptingNewSubscriptions {
			return nil, ErrPlanNotAcceptingNew
		}
	}

	// Find or create the user. Email is the lookup key — but in the
	// production schema emails live on social_identities, not on the
	// users table. So we look up by identity, fall back to creating
	// both a user + a synthetic identity.
	identities, err := s.identityRepo.FindByEmail(ctx, req.Email)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, fmt.Errorf("find identity: %w", err)
	}
	var user *model.User
	if len(identities) > 0 {
		user, err = s.userRepo.FindByID(ctx, identities[0].UserID)
		if err != nil {
			return nil, fmt.Errorf("find user: %w", err)
		}
	} else {
		// Create a fresh user + a synthetic identity so future logins
		// (GitHub OAuth or /test/login) can also find this user.
		nick := req.Email
		user = &model.User{
			ID:       GenerateUUID(),
			Nickname: &nick,
			Status:   "active",
		}
		if err := s.userRepo.Create(ctx, user); err != nil {
			return nil, fmt.Errorf("create user: %w", err)
		}
		email := req.Email
		if err := s.identityRepo.Create(ctx, &model.SocialIdentity{
			ID:          GenerateUUID(),
			UserID:      user.ID,
			Provider:    "github",
			ProviderUID: "l3-e2e-" + user.ID,
			Email:       &email,
		}); err != nil {
			return nil, fmt.Errorf("create identity: %w", err)
		}
	}

	// Account-status guard.
	if user.Status == "suspended" {
		return nil, ErrUserSuspended
	}
	if user.Status == "deleted" {
		return nil, ErrUserDeleted
	}

	return s.issueTokensForUserWithPlan(ctx, user, req.AppID, &req.Email, requestedPlan)
}

// issueTokensForUser is the shared token-issuance tail used by every
// login path (LoginWithProfile for OAuth callbacks and TestLogin for the
// dev-only /test/login endpoint). Keeping a single implementation guarantees
// refresh-token rotation, JWT claims, session schema, and the (plan,
// has_access) view stay identical across paths.
//
// Callers are responsible for the app existence/active check, user account
// status guard, and email binding. This tail starts at "we have a verified
// user; issue tokens for this app".
//
// Plan selection for the response and access-token scope:
//   - Active, unexpired subscription: surface that plan; its apps become scope
//     only while the plan remains active.
//   - No subscription: no chosen plan and an empty scope.
//   - Expired subscription: preserve the historical plan in the response for
//     renewal UI, but force the token scope and has_access to empty/false.
//   - TestLogin may supply an explicit requested plan for a user with no
//     subscription; this is not a default-plan fallback.
func (s *AuthService) issueTokensForUser(ctx context.Context, user *model.User, appID string, overrideEmail *string) (*LoginResponse, error) {
	return s.issueTokensForUserWithPlan(ctx, user, appID, overrideEmail, nil)
}

func (s *AuthService) issueTokensForUserWithPlan(ctx context.Context, user *model.User, appID string, overrideEmail *string, requestedPlan *model.Plan) (*LoginResponse, error) {
	// Capture a single `now` so the expiry check inside
	// resolvePlanForTokenIssuanceWithPlan and the one inside
	// scopeForTokenIssuance see the same reference time. Without this,
	// a subscription that expires between the two reads would yield
	// hasAccess=true with scope=[] — a quietly broken token.
	now := time.Now()
	chosenPlan, surfacePlanID, surfacePlanName, hasAccess, expiresAt, channel, autoRenew, err := s.resolvePlanForTokenIssuanceWithPlan(ctx, user.ID, appID, requestedPlan, now)
	if err != nil {
		return nil, err
	}

	scope := scopeForTokenIssuance(chosenPlan, expiresAt, now)
	accessToken, err := s.tokenSvc.SignAccessToken(user.ID, appID, scope)
	if err != nil {
		return nil, fmt.Errorf("sign access token: %w", err)
	}
	refreshTokenRaw, err := GenerateRefreshToken()
	if err != nil {
		return nil, fmt.Errorf("generate refresh token: %w", err)
	}
	session := &model.Session{
		ID:           GenerateUUID(),
		UserID:       user.ID,
		AppID:        appID,
		SessionType:  "refresh",
		RefreshToken: hashToken(refreshTokenRaw),
		Scope:        scope,
		Revoked:      false,
		ExpiresAt:    now.Add(s.tokenSvc.RefreshTTL),
	}
	if err := s.sessionRepo.Create(ctx, session); err != nil {
		return nil, fmt.Errorf("create session: %w", err)
	}

	// Pick the email for the response. LoginWithProfile leaves it as
	// user.Email (already set from the matching identity). TestLogin
	// passes the email it looked up via overrideEmail because the
	// synthetic identity's email column is what /test/login's caller
	// actually authenticated against.
	respEmail := user.Email
	if overrideEmail != nil {
		respEmail = overrideEmail
	}

	state := accessState(surfacePlanID, hasAccess, expiresAt, now)
	return &LoginResponse{
		AccessState:  state,
		AccessToken:  accessToken,
		RefreshToken: refreshTokenRaw,
		User: UserInfo{
			ID:        user.ID,
			Nickname:  user.Nickname,
			Email:     respEmail,
			AvatarURL: user.AvatarURL,
		},
		Subscription: &SubscriptionInfo{
			Plan: state.Plan, Status: state.Status, TrialExpiresAt: state.TrialExpiresAt, SubscriptionExpiresAt: state.SubscriptionExpiresAt,
			PlanID:         surfacePlanID,
			PlanName:       surfacePlanName,
			HasAccess:      hasAccess,
			ExpiresAt:      expiresAt,
			IsAcceptingNew: chosenPlan != nil && chosenPlan.IsActive && chosenPlan.AcceptingNewSubscriptions,
			Channel:        channel,
			AutoRenew:      autoRenew,
		},
	}, nil
}

// resolvePlanForTokenIssuance collapses the three-state plan decision shared
// by login and refresh. chosenPlan is nil when no active subscription exists;
// an expired subscription preserves its historical plan for the renewal CTA,
// while scopeForTokenIssuance prevents that plan from granting token scope.
//
// now is the reference time for the expiry check; see
// resolvePlanForTokenIssuanceWithPlan for the rationale on why this is
// threaded explicitly (a subscription expiring between hasAccess
// evaluation and scope computation would otherwise produce a quietly
// inconsistent response).
func (s *AuthService) resolvePlanForTokenIssuance(ctx context.Context, userID, appID string, now time.Time) (chosenPlan *model.Plan, surfacePlanID, surfacePlanName string, hasAccess bool, expiresAt *time.Time, channel *string, autoRenew bool, err error) {
	return s.resolvePlanForTokenIssuanceWithPlan(ctx, userID, appID, nil, now)
}

// resolvePlanForTokenIssuanceWithPlan additionally accepts the explicit plan
// selected by the dev-only TestLogin path. It is used only when the user has no
// subscription and is not a replacement for the retired default-plan lookup.
//
// now is captured once at the start of the function so that hasAccess and
// the scope computed downstream (via scopeForTokenIssuance) both see the
// same reference time. Without this, a subscription that expires between
// the two time.Now() reads (one inside peekSubscription via
// sub.ExpiresAt.Before(time.Now()), one inside scopeForTokenIssuance)
// could yield hasAccess=true with scope=[] — internally inconsistent
// (and a security smell: the response says "you have access" but the
// token can't reach any app). Callers should always pass the time they
// want the policy evaluated against.
func (s *AuthService) resolvePlanForTokenIssuanceWithPlan(ctx context.Context, userID, appID string, requestedPlan *model.Plan, now time.Time) (chosenPlan *model.Plan, surfacePlanID, surfacePlanName string, hasAccess bool, expiresAt *time.Time, channel *string, autoRenew bool, err error) {
	sub, expired, err := s.peekSubscription(ctx, userID, now)
	if err != nil {
		return nil, "", "", false, nil, nil, false, err
	}
	// Compute expired against the SAME `now` we pass to
	// scopeForTokenIssuance so the two decisions can't disagree.
	// (expired is captured above by peekSubscription.)

	// A scheduled status transition may have moved an expired membership
	// out of the active index. Surface the last expiry without issuing scope.
	if sub == nil && requestedPlan == nil {
		history, historyErr := s.subRepo.ListByUserAndProduct(ctx, userID, model.ProductKayaMembership)
		if historyErr != nil {
			return nil, "", "", false, nil, nil, false, fmt.Errorf("membership history: %w", historyErr)
		}
		for i := len(history) - 1; i >= 0; i-- {
			if history[i].Status == "expired" && isExpiredAt(&history[i], now) {
				sub = &history[i]
				expired = true
				break
			}
		}
	}
	if sub == nil {
		if requestedPlan == nil {
			return nil, "", "", false, nil, nil, false, nil
		}
		hasAccess = requestedPlan.IsActive && slices.Contains(requestedPlan.Apps, appID)
		return requestedPlan, requestedPlan.ID, requestedPlan.Name, hasAccess, nil, nil, false, nil
	}

	plan, err := s.planRepo.FindByID(ctx, sub.PlanID)
	if err != nil {
		if expired {
			// Keep login/refresh available if a historical plan lookup is
			// temporarily unavailable. The placeholder carries only the
			// subscription id; scopeForTokenIssuance fails closed because
			// the placeholder is not active.
			return &model.Plan{ID: sub.PlanID}, sub.PlanID, "", false, sub.ExpiresAt, sub.Channel, sub.AutoRenew, nil
		}
		return nil, "", "", false, nil, nil, false, fmt.Errorf("get plan: %w", err)
	}
	// expired is already computed against `now` (see peekSubscription
	// call site above), so the two branches agree on whether the
	// subscription has expired. A subscription that expires between
	// this call and scopeForTokenIssuance cannot produce the
	// inconsistent hasAccess=true / scope=[] result the D9 fix guards
	// against.
	if expired {
		return plan, plan.ID, plan.Name, false, sub.ExpiresAt, sub.Channel, sub.AutoRenew, nil
	}

	hasAccess = plan.ID != "free" && plan.IsActive && slices.Contains(plan.Apps, appID)
	if hasAccess && sub.PlanID == trialPlanID && s.ensureTrial != nil {
		if err := s.ensureTrial(ctx, userID); err != nil {
			log.Printf("trial model grant: %v", err)
			// Preserve login and retry the idempotent grant on refresh.
			// A missing mapping must not advertise usable chat access.
			return nil, plan.ID, plan.Name, false, sub.ExpiresAt, sub.Channel, sub.AutoRenew, nil
		}
	}
	return plan, plan.ID, plan.Name, hasAccess, sub.ExpiresAt, sub.Channel, sub.AutoRenew, nil
}

// scopeForTokenIssuance returns the currently authorized plan apps. Expired
// subscriptions retain a chosen plan only for response rendering, and inactive
// plans are historical records rather than active authorization grants.
//
// now is the reference time for the expiry check; pass the same value
// resolvePlanForTokenIssuanceWithPlan captured so a subscription that
// expires between hasAccess evaluation and this call cannot produce
// hasAccess=true / scope=[] (see the resolvePlanForTokenIssuanceWithPlan
// comment for the full rationale).
func scopeForTokenIssuance(chosenPlan *model.Plan, expiresAt *time.Time, now time.Time) []string {
	if chosenPlan == nil || chosenPlan.ID == "free" || !chosenPlan.IsActive || (expiresAt != nil && !expiresAt.After(now)) {
		return []string{}
	}
	return chosenPlan.Apps
}

// Logout revokes the refresh token. Idempotent: a missing/expired session
// is treated as success. Other DB errors are propagated so the caller can
// distinguish "nothing to revoke" from "DB unreachable".
func (s *AuthService) Logout(ctx context.Context, refreshToken string) error {
	session, err := s.sessionRepo.FindByRefreshToken(ctx, hashToken(refreshToken), "refresh")
	if errors.Is(err, sql.ErrNoRows) {
		return nil // already invalid / expired
	}
	if err != nil {
		return fmt.Errorf("find session: %w", err)
	}
	return s.sessionRepo.Revoke(ctx, session.ID)
}

// refreshRotationGraceWindow bounds how long after a refresh-token rotation a
// retry presenting the OLD token is treated as a legitimate lost-response
// retry (the client never received the rotation response) rather than a token
// replay. Sized for mobile clients on flaky networks: long enough for the
// client's own timeout + one retry, short enough that a stolen-token replay
// is still caught quickly. Refresh tokens are only usable within this window
// after being rotated out.
//
// revoked_at is stamped by the DB clock (now()) while the comparison uses the
// app server's clock — keep hosts on NTP; a skewed app clock shrinks (ahead)
// or stretches (behind) the effective window.
const refreshRotationGraceWindow = 60 * time.Second

// maxRotationChainHops bounds the rotated_to chain walk in RefreshToken so a
// pathological chain (or a bug writing a cycle) cannot loop forever. Repeated
// lost responses produce one hop per lost rotation; real chains are 1-2 hops.
const maxRotationChainHops = 10

// graceSuccessor follows one rotated_to hop from a revoked session. It
// returns ErrInvalidRefreshToken when the hop is not a legitimate
// lost-response retry: the session was revoked outside the grace window, or
// revoked by something other than a rotation (RevokedAt/RotatedTo NULL), or
// the chain dangles. A DB error other than ErrNoRows is wrapped and returned
// for the caller to surface as a 500 (no chain revoke on transient errors).
func (s *AuthService) graceSuccessor(ctx context.Context, cur *model.Session, now time.Time) (*model.Session, error) {
	withinGrace := cur.RotatedTo != nil && cur.RevokedAt != nil &&
		now.Sub(*cur.RevokedAt) <= refreshRotationGraceWindow
	if !withinGrace {
		return nil, ErrInvalidRefreshToken
	}
	next, err := s.sessionRepo.FindByID(ctx, *cur.RotatedTo)
	if errors.Is(err, sql.ErrNoRows) {
		// Dangling chain — cannot happen with the rotated_to FK in place;
		// treat as reuse rather than issuing tokens.
		return nil, ErrInvalidRefreshToken
	}
	if err != nil {
		return nil, fmt.Errorf("find rotation successor: %w", err)
	}
	// Defence in depth: rotated_to is only ever written by RotateRefresh
	// (same-user, refresh-type successor), so a mismatch means direct DB
	// manipulation — refuse to cross identity or session-type boundaries.
	if next.UserID != cur.UserID || next.SessionType != "refresh" {
		return nil, ErrInvalidRefreshToken
	}
	return next, nil
}

// revokeChainForReuse is the theft response to confirmed refresh-token
// reuse: revoke the compromised session's rotation chain (its rotated_to
// descendants). Independent sessions of the same (user, app) — e.g. a
// fresh OAuth login — are NOT descendants of the stolen token and stay
// live. (2026-09-16 prod incident: the previous family-wide revoke let a
// stale browser cookie, racing the post-login /auth/session call, nuke the
// just-created login session — re-login became impossible until the user
// cleared cookies.) Best-effort: a failure is logged, not surfaced, so the
// caller's 401 response is unaffected.
func (s *AuthService) revokeChainForReuse(ctx context.Context, session *model.Session) {
	if err := s.sessionRepo.RevokeChainFrom(ctx, session.ID); err != nil {
		log.Printf("refresh: chain revoke failed: %v", err)
	}
}

// RefreshToken refreshes access token using refresh token.
func (s *AuthService) RefreshToken(ctx context.Context, refreshToken, appID string) (*LoginResponse, error) {
	// IncludeRevoked variant: a revoked-but-recently-rotated session is NOT
	// immediately "invalid" — it may be a legitimate lost-response retry
	// (mobile client never saw the rotation response). The grace-window
	// decision happens at the rotation site below.
	session, err := s.sessionRepo.FindByRefreshTokenIncludeRevoked(ctx, hashToken(refreshToken), "refresh")
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrInvalidRefreshToken
	}
	if err != nil {
		return nil, fmt.Errorf("find session: %w", err)
	}

	user, err := s.userRepo.FindByID(ctx, session.UserID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrUserNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("find user: %w", err)
	}

	// Enforce account status — don't keep issuing tokens to suspended/deleted users.
	if user.Status == "suspended" {
		return nil, ErrUserSuspended
	}
	if user.Status == "deleted" {
		return nil, ErrUserDeleted
	}

	// Fall back to session's app_id if not provided
	if appID == "" {
		appID = session.AppID
	}

	// Verify the resolved app still exists and is active. Without this, a
	// refresh issued while the app was active could keep working after the
	// app is disabled.
	app, err := s.appRepo.FindByID(ctx, appID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrAppNotFound
		}
		return nil, fmt.Errorf("find app: %w", err)
	}
	if !app.IsActive {
		return nil, ErrAppInactive
	}

	// Capture a single `now` so hasAccess (via the expiry check inside
	// resolvePlanForTokenIssuance) and the scope computed by
	// scopeForTokenIssuance both see the same reference time. Without
	// this, a subscription that expires between the two reads would
	// yield hasAccess=true with scope=[] — a quietly broken token
	// (response says "you have access" but the token can't reach any
	// app). See resolvePlanForTokenIssuanceWithPlan for the full
	// rationale.
	now := time.Now()
	chosenPlan, surfacePlanID, surfacePlanName, hasAccess, expiresAt, channel, autoRenew, err := s.resolvePlanForTokenIssuance(ctx, user.ID, appID, now)
	if err != nil {
		return nil, err
	}

	scope := scopeForTokenIssuance(chosenPlan, expiresAt, now)
	accessToken, err := s.tokenSvc.SignAccessToken(user.ID, appID, scope)
	if err != nil {
		return nil, fmt.Errorf("sign access token: %w", err)
	}

	newRefreshTokenRaw, err := GenerateRefreshToken()
	if err != nil {
		return nil, fmt.Errorf("generate refresh token: %w", err)
	}

	newSession := &model.Session{
		ID:           GenerateUUID(),
		UserID:       user.ID,
		AppID:        appID,
		SessionType:  "refresh",
		RefreshToken: hashToken(newRefreshTokenRaw),
		Scope:        scope,
		Revoked:      false,
		ExpiresAt:    now.Add(s.tokenSvc.RefreshTTL),
	}
	// Rotate, with grace-window disambiguation for the already-revoked case.
	// A revoked presented session means either (a) a lost-response retry —
	// the rotation committed but the client never saw the response, so it
	// legitimately retries with the old token — or (b) a token replay. Since
	// only token hashes are stored we cannot re-issue the lost token; instead
	// we walk the rotated_to chain (within refreshRotationGraceWindow) to the
	// live successor and rotate THAT, issuing the client a fresh pair. A
	// replay outside the window, or on a session revoked by something other
	// than a rotation (logout, chain revoke — rotated_to is NULL), is still
	// treated as theft: revoke the compromised chain and 401.
	target := session
	rotated := false
	var reuseErr error
	for hops := 0; hops < maxRotationChainHops && !rotated; hops++ {
		if target.Revoked {
			next, gerr := s.graceSuccessor(ctx, target, now)
			if gerr != nil {
				reuseErr = gerr
				break
			}
			target = next
			continue
		}
		if target.ExpiresAt.Before(now) {
			// An EXPIRED chain tail is not evidence of theft (pre-020 an
			// expired token was a silent 401 at lookup) — plain 401, no
			// chain revoke. Practically near-unreachable: the lookup
			// already filters expiry, and a chain tail is ≤ grace-window
			// old with an hours-long TTL.
			return nil, ErrInvalidRefreshToken
		}
		rerr := s.sessionRepo.RotateRefresh(ctx, target.ID, newSession)
		if rerr == nil {
			rotated = true
			break
		}
		if !errors.Is(rerr, ErrSessionAlreadyRevoked) {
			return nil, fmt.Errorf("rotate refresh token: %w", rerr)
		}
		// A concurrent rotation won the race between our lookup and our
		// RotateRefresh — re-read the row and let the grace walk decide
		// whether this is a legitimate retry.
		fresh, ferr := s.sessionRepo.FindByID(ctx, target.ID)
		if ferr != nil {
			return nil, fmt.Errorf("re-read session after rotation race: %w", ferr)
		}
		target = fresh
	}
	if !rotated {
		if reuseErr != nil && !errors.Is(reuseErr, ErrInvalidRefreshToken) {
			// reuseErr is a DB error from the chain walk. Only confirmed
			// reuse earns the chain revoke — a transient DB failure must
			// not nuke the user's sessions.
			return nil, reuseErr
		}
		if reuseErr == nil {
			// Hop limit exhausted on pure rotation-race contention without
			// a confirmed reuse verdict — surface a 500 rather than
			// revoking innocent sessions.
			return nil, fmt.Errorf("refresh rotation did not converge within %d hops", maxRotationChainHops)
		}
		// Confirmed reuse: revoke the compromised session's rotation chain
		// (rotated_to descendants). Chain links are server-written by
		// RotateRefresh, so the attacker-controlled request appID plays no
		// role here; independent sessions (fresh logins) stay live.
		s.revokeChainForReuse(ctx, session)
		return nil, ErrInvalidRefreshToken
	}

	userEmail := HydrateUserEmail(ctx, user.Email, user.ID, s.identityRepo, "refresh token")

	state := accessState(surfacePlanID, hasAccess, expiresAt, now)
	return &LoginResponse{
		AccessState:  state,
		AccessToken:  accessToken,
		RefreshToken: newRefreshTokenRaw,
		User: UserInfo{
			ID:        user.ID,
			Nickname:  user.Nickname,
			Email:     userEmail,
			AvatarURL: user.AvatarURL,
		},
		Subscription: &SubscriptionInfo{
			Plan: state.Plan, Status: state.Status, TrialExpiresAt: state.TrialExpiresAt, SubscriptionExpiresAt: state.SubscriptionExpiresAt,
			PlanID:         surfacePlanID,
			PlanName:       surfacePlanName,
			HasAccess:      hasAccess,
			ExpiresAt:      expiresAt,
			IsAcceptingNew: chosenPlan != nil && chosenPlan.IsActive && chosenPlan.AcceptingNewSubscriptions,
			Channel:        channel,
			AutoRenew:      autoRenew,
		},
	}, nil
}
