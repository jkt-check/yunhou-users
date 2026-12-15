package service

import (
	"errors"
	"fmt"

	"github.com/yunhou/users/internal/model"
)

// ErrSessionAlreadyRevoked is re-exported from the model package so service
// code can keep referring to it without an explicit model import at every
// call site. The canonical definition lives in model/session.go to avoid an
// import cycle (repo → service would otherwise happen).
var ErrSessionAlreadyRevoked = model.ErrSessionAlreadyRevoked

// Sentinel errors returned by services. Handlers and other callers should
// match these with errors.Is(), not by comparing err.Error() strings — that
// coupling is exactly the bug class fixed in the auth/subscription work.
//
// Errors here are the user-facing classification: each one corresponds to a
// distinct HTTP-shaped outcome. Anything not on this list is an internal
// error and should be surfaced as a generic 500.
var (
	ErrInvalidProviderToken = errors.New("invalid provider token")
	ErrUnsupportedProvider  = errors.New("unsupported provider")

	ErrInvalidRefreshToken = errors.New("invalid refresh token")
	ErrUserNotFound        = errors.New("user not found")
	ErrUserSuspended       = errors.New("user is suspended")
	ErrUserDeleted         = errors.New("user is deleted")

	ErrSubscriptionNotFound = errors.New("subscription not found")
	ErrAlreadyCancelled     = errors.New("already cancelled")
	ErrCannotRenewCancelled = errors.New("cannot renew a cancelled subscription")
	ErrInvalidExpiresAt     = errors.New("expires_at must be non-nil and in the future")
	ErrUserHasActiveSub     = errors.New("user already has an active subscription")
	// ErrUserHasPendingOrder: an auto-renew channel (Paddle) checkout is
	// already open for this user+product — a second one would mint two
	// channel-side auto-renew subscriptions if both get paid. Distinct
	// from ErrUserHasActiveSub since 2026-10-03: the user has NOT paid
	// anything yet, and the active-sub wording made a real subscriber
	// believe checkout was impossible rather than "retry shortly".
	ErrUserHasPendingOrder = errors.New("you have an unfinished checkout in progress")
	ErrPlanDowngrade       = errors.New("downgrade to a shorter billing cycle is not allowed with an active subscription")
	ErrSubscriptionExists  = errors.New("subscription already exists for this user")
	ErrAppNotFound         = errors.New("app not found")
	ErrAppInactive         = errors.New("app is inactive")

	ErrPlanNotFound      = errors.New("plan not found")
	ErrPlanInactive      = errors.New("plan is inactive")
	ErrPaidPlanForbidden = errors.New("paid plan: payment required, cannot self-subscribe")
	// ErrSelfServiceProductForbidden: the self-serve subscribe endpoint only
	// ever creates kaya-membership free plans. Coding-plan subscriptions
	// (even price-0 ones) are created exclusively by the payment pipeline,
	// whose entitlement-grant backstop requires a paid order as evidence
	// (Task 10, design §4.1/§4.3).
	ErrSelfServiceProductForbidden = errors.New("self-service subscription is not available for this product")
	ErrPlanNotAcceptingNew         = errors.New("plan is not accepting new subscriptions")
	ErrPlanCurrencyMismatch        = errors.New("plan currency does not match order currency")
	ErrInvalidAppID                = errors.New("plan apps contains unknown or inactive app_id")
	ErrDeprecatedDefaultPlan       = model.ErrDeprecatedDefaultPlan

	// Payment flow (design doc + webhook doc).
	ErrOrderNotFound           = errors.New("order not found")
	ErrOrderNotPending         = errors.New("order is not in pending status")
	ErrOrderChannelMismatch    = errors.New("order already has a paid payment on a different channel")
	ErrOrderAlreadyTerminal    = errors.New("order is in a non-recoverable terminal state")
	ErrPaymentNotFound         = errors.New("payment not found")
	ErrPaymentNotPaid          = errors.New("payment is not in paid status")
	ErrRefundNotFound          = errors.New("refund not found")
	ErrRefundAmountInvalid     = errors.New("refund amount must be > 0 and <= payment amount")
	ErrRefundSumExceedsPayment = errors.New("sum of refunds would exceed payment amount")
	ErrRefundChannelFailed     = errors.New("channel refund API call failed")
	ErrMissingIdempotencyKey   = errors.New("missing Idempotency-Key header")
	ErrInvalidChannel          = errors.New("invalid channel")
	// ErrInvalidAttribution: the optional attribution payload on
	// POST /payments/orders is not a decodable attribution object
	// (e.g. a scalar or array where an object is required). Mapped to
	// 400 in the payment handler; the order row is not created.
	ErrInvalidAttribution = errors.New("invalid attribution")

	// Chat proxy (POST /chat → LLM upstream, SSE).
	ErrChatNotEnabled = errors.New("chat is not enabled")
	ErrChatNoAccess   = errors.New("active subscription with access to this app is required")
	// Both match the legacy access sentinel. HTTP responses keep its message.
	ErrChatSubscriptionExpired = fmt.Errorf("%w: subscription expired", ErrChatNoAccess)
	ErrChatEntitlementNotReady = fmt.Errorf("%w: entitlement not ready", ErrChatNoAccess)
	ErrChatUnknownModel        = errors.New("unknown model")
	ErrChatModelNotAllowed     = errors.New("model not allowed")
	ErrChatRequestShape        = errors.New("chat request shape is not supported by the selected model")
	ErrChatModelNoVision       = errors.New("the selected model does not support image input")
	// ErrChatCapabilityUnsupported: T8 —— 请求要的能力（图片 / 显式推理档位）
	// 在已发布目录里**没有任何部署能承载**。请求从未出站、零预占、零计费，
	// 因此必须与「上游拒绝」（ErrChatUpstreamRejected，502）严格分开：这是
	// 客户端可修的能力不兼容，重试同一个请求不会成功。
	ErrChatCapabilityUnsupported = errors.New("the selected model has no deployment that can serve this request")
	ErrChatRateLimited           = errors.New("chat upstream rate limit exceeded")
	ErrChatUpstreamError         = errors.New("chat upstream error")
	ErrChatUpstreamRejected      = errors.New("chat request rejected by upstream")
	// ErrChatRequestLimited: /chat 的**本地**限制拒绝（业务速率 RPM/TPM、
	// 并发上限、额度/余额不足、Key 预算耗尽）。这类请求**从未出站** ——
	// 与 ErrChatRateLimited（上游 429，文案说的是上游）严格分开：客户端
	// 看到的说明必须说清是本地限制，绝不能把一个没出站的请求说成上游错误。
	ErrChatRequestLimited = errors.New("chat request rejected by a usage limit")
	// ErrChatNotReady: 服务未就绪（目录冷启动无快照 / 默认模型未发布）。
	// 映射 503 + Retry-After，与 403（无权限）严格区分。
	ErrChatNotReady = errors.New("chat service is temporarily unavailable")
	// ErrChatConfigUnavailable: 服务端**配置**不可用（已发布目录里该模型
	// 没有可调度路由、权益策略带未实现的超额模式……）。它与
	// ErrChatUpstreamError（上游临时故障）和 ErrChatNotReady（目录未就绪）
	// 严格分开：配置错误**不会自己恢复**，重试没有意义，因此不承诺
	// Retry-After（T7）。
	ErrChatConfigUnavailable = errors.New("chat configuration unavailable")

	// Usage analytics (/user/usage/heartbeat + /admin/stats/*). Wrapped
	// with a detail message (fmt.Errorf %w); handlers map it to 400.
	ErrUsageInvalidParam = errors.New("invalid usage stats parameter")

	// relay ticket 校验失败(伪造/篡改/过期/错误 aud/错误 secret 统一口径,
	// 不向连接方泄露具体原因)。
	ErrRelayTicketInvalid = errors.New("invalid relay ticket")

	// relay entitlement 拒绝(spec §3.1 固定文案,handler 映射 403)。
	ErrRelayNoAccess = errors.New("remote access requires paid plan")

	// Dashboard 运营 admin API(/admin/ops/metrics、/admin/users/*)。
	// ErrAdminInvalidParam → 400;ErrAdminVipRejected → 409。均通过
	// AdminParamError / AdminVipRejection 包装,Error() 即面向运营的
	// 文案(dashboard 透传 message,不解析 code)。
	ErrAdminInvalidParam = errors.New("invalid admin parameter")
	ErrAdminVipRejected  = errors.New("vip operation rejected")
)

// Normalized codes classifying an upstream 4xx rejection. Surfaced to
// clients (data.upstream_code) so they can tell a retryable-by-rewrite
// failure (context length) apart from billing and content-policy ones.
const (
	UpstreamCodeContextLengthExceeded = "context_length_exceeded"
	UpstreamCodeContentFilter         = "content_filter"
	UpstreamCodeInsufficientBalance   = "insufficient_balance"
	UpstreamCodeInvalidRequest        = "invalid_request"
)

// ChatUpstreamRejection carries the structured detail of an upstream 4xx
// (≠429): the real status, a normalized code, and the sanitized upstream
// message. It unwraps to ErrChatUpstreamRejected, so existing errors.Is
// mappings keep working; the handler additionally surfaces the fields.
type ChatUpstreamRejection struct {
	Status  int    // real upstream HTTP status
	Code    string // one of the UpstreamCode* constants
	Message string // sanitized upstream error message (capped)
}

func (e *ChatUpstreamRejection) Error() string {
	return fmt.Sprintf("%s (status %d, code %s): %s", ErrChatUpstreamRejected, e.Status, e.Code, e.Message)
}

func (e *ChatUpstreamRejection) Unwrap() error { return ErrChatUpstreamRejected }

// ChatLimitError is the /chat LOCAL limit rejection (business RPM/TPM,
// concurrency cap, quota/balance exhaustion, Key budget): it carries the
// business code so the client can tell the classes apart (the /chat
// envelope has no separate code field — the HTTP status is the code and
// the message names the class).
//
// It unwraps to BOTH sentinels: ErrChatRequestLimited is the accurate one
// for a local limit, and ErrChatRateLimited stays as the compatibility
// bridge so every existing "429 → back off and retry" client path keeps
// working unchanged (the local limit is a 429 for the client either way).
type ChatLimitError struct {
	// Code is the business code: rate_limited / insufficient_capacity /
	// quota_exceeded / insufficient_balance.
	Code string
	// RetryAfterSeconds is known rate recovery time; nonpositive means unknown.
	RetryAfterSeconds int
}

func (e *ChatLimitError) Error() string {
	return fmt.Sprintf("%s (%s)", ErrChatRequestLimited, e.Code)
}

// Unwrap exposes both sentinels (Go multi-error unwrapping).
func (e *ChatLimitError) Unwrap() []error {
	return []error{ErrChatRequestLimited, ErrChatRateLimited}
}

// AdminParamError carries a client-safe validation message for the
// dashboard admin API (invalid tz / empty search query / ...). It unwraps
// to ErrAdminInvalidParam so handlers map it to 400 while Error() returns
// exactly the operator-facing text (no sentinel prefix leak).
type AdminParamError struct {
	Reason string
}

func (e *AdminParamError) Error() string { return e.Reason }
func (e *AdminParamError) Unwrap() error { return ErrAdminInvalidParam }

// AdminVipRejection is a VIP write rejected by a business rule (lifetime
// VIP, retired plan, concurrent status change). It unwraps to
// ErrAdminVipRejected → 409; Error() is the operator-facing Chinese
// message that dashboard renders verbatim.
type AdminVipRejection struct {
	Reason string
}

func (e *AdminVipRejection) Error() string { return e.Reason }
func (e *AdminVipRejection) Unwrap() error { return ErrAdminVipRejected }

// ChatRateError carries the upstream's HTTP retry advice across both routers.
type ChatRateError struct{ RetryAfter string }

func (e *ChatRateError) Error() string { return ErrChatRateLimited.Error() }
func (e *ChatRateError) Unwrap() error { return ErrChatRateLimited }

// ChatForbiddenReason is the stable top-level reason for Kaya 403 responses.
// Match specific wrapped errors before their shared legacy sentinel.
func ChatForbiddenReason(err error) string {
	switch {
	case errors.Is(err, ErrChatSubscriptionExpired):
		return "subscription_expired"
	case errors.Is(err, ErrChatEntitlementNotReady):
		return "entitlement_not_ready"
	case errors.Is(err, ErrChatModelNotAllowed):
		return "model_not_allowed"
	case errors.Is(err, ErrChatNoAccess):
		return "subscription_required"
	default:
		return ""
	}
}
