// Package providers holds the upstream protocol adapters of the inference
// module (设计 §3 providers: 协议适配、流式解析、上游能力声明).
//
// The OpenAI Chat Completions and Anthropic Messages adapters are
// selectively adapted from the feat/multi-model-gateway candidate branch
// (internal/llm/{openai,anthropic,anthropic_stream}.go, 基线报告 §3.2
// 定向复用清单). The candidate's lossy billing semantics are NOT inherited:
// usage is tracked incrementally with nil-vs-zero fidelity (unknown never
// collapses into 0), streaming usage is always explicitly requested, and
// the terminal state follows the protocol end marker ([DONE] /
// message_stop), never a bare EOF.
package providers

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/yunhou/users/internal/inference/accounting"
	"github.com/yunhou/users/internal/inference/domain"
	"github.com/yunhou/users/internal/model"
)

// ChatRequest is the protocol-neutral internal chat call. Messages use the
// OpenAI-compatible shape (internal/model.ChatMessage); Anthropic upstreams
// translate from it. Fields the module cannot honor are rejected at parse
// time by the httpapi layer — a request that reaches an adapter is already
// capability-checked (设计: 不支持的工具/模态明确报错，不能静默丢字段).
type ChatRequest struct {
	// Model is the resolved PUBLIC model id (routing rewrites it to the
	// upstream model name at dispatch).
	Model    string
	Messages []model.ChatMessage
	Stream   bool
	// MaxTokens is the client-declared output cap; the admission gate
	// forces min(client, model hard limit) — see quota.EffectiveOutputCap.
	MaxTokens *int64
	// Tools are opaque OpenAI tool schemas, relayed verbatim.
	Tools []json.RawMessage
	// ToolChoice is relayed verbatim when present.
	ToolChoice          json.RawMessage
	ResponseFormat      json.RawMessage
	StreamOptions       map[string]json.RawMessage
	UseCompletionTokens bool
	// ThinkingEnabled toggles reasoning mode (OpenAI thinking / Anthropic
	// extended thinking). Nil preserves the upstream default; false must
	// explicitly disable it. Enabling requires SupportsReasoning.
	ThinkingEnabled *bool
	// ReasoningEffort is the EXPLICITLY requested reasoning-effort level
	// ("low" | "medium" | "high" | "xhigh" | "minimal"). Empty = the client
	// asked for reasoning without naming a level, and the adapter applies
	// its protocol's default. A level the upstream protocol cannot express
	// is REFUSED before dispatch (routing skips the candidate, the adapter
	// refuses defensively) — it is never folded into another level and
	// never silently ignored. An explicit effort takes precedence over
	// ThinkingEnabled, including an explicit false toggle.
	ReasoningEffort string
	// ThinkingBudget is the client-declared Anthropic thinking budget
	// (budget_tokens). Nil means the adapter's default. Only the anthropic
	// adapter consumes it; other adapters ignore it (their protocols have
	// no budget concept — documented in the capability matrix).
	ThinkingBudget *int64
	// Passthrough carries the allowlisted sampling parameters
	// (temperature, top_p, stop, presence_penalty, frequency_penalty,
	// seed). Each adapter maps what its protocol supports and rejects the
	// rest instead of silently dropping them.
	Passthrough map[string]any
}

// Auth is the resolved outbound credential of one dispatch: the
// credential's auth type plus the usable secret. The sealed OAuth bundle
// never reaches this layer — for an "oauth" credential the Token is the
// ACCESS TOKEN alone (never the bundle JSON, never the refresh token).
type Auth struct {
	// Type is the credential's auth type: "api_key" | "service" | "oauth".
	Type string
	// Token is the usable outbound secret (never logged).
	Token string
}

// The credential auth types the gateway may dispatch.
const (
	AuthTypeAPIKey  = "api_key"
	AuthTypeService = "service"
	AuthTypeOAuth   = "oauth"
)

// Call is one upstream dispatch: the routed deployment, the resolved secret
// material, the forced output cap, and the tracing id.
type Call struct {
	Deployment *domain.Deployment
	// Auth is the resolved upstream credential (never logged).
	Auth Auth
	// RequestID is the gateway's logical request id, propagated as the
	// X-Request-Id tracing boundary (operator headers can never override
	// it — domain.ValidateCustomHeaders).
	RequestID string
	Request   *ChatRequest
	// ClientProtocol selects the caller's output surface. Empty preserves
	// raw Chat behavior for callers that do not request native translation.
	ClientProtocol domain.Protocol
	// OutputCap is the forced output ceiling forwarded upstream (设计 §7.2:
	// 不允许无限输出).
	OutputCap int64
	// ExtraHeaders come from the deployment's extension config; they were
	// blacklist-validated at write time and are re-validated at dispatch.
	ExtraHeaders map[string]string
}

// Adapter normalizes one upstream wire protocol.
type Adapter interface {
	Protocol() domain.Protocol
	Capabilities() domain.AdapterCapabilities
	// Inclusion declares which buckets the upstream's raw usage totals
	// already contain, so metering and accounting share ONE overlap rule
	// (设计 §7.1: 适配器负责规范化重叠语义).
	Inclusion() accounting.Inclusion
	// BuildPayload renders the upstream request body. OutputCap is always
	// forwarded as the protocol's hard output limit.
	BuildPayload(call *Call) ([]byte, error)
	// AuthHeaders turns the resolved credential into the protocol's auth
	// headers (Authorization: Bearer vs x-api-key). An auth type the
	// protocol does not support is REFUSED with an error — the adapter
	// never guesses a header slot for material it does not understand.
	AuthHeaders(auth Auth) (map[string]string, error)
	// WrapStream converts an upstream streaming 200 body into an
	// OpenAI-shaped SSE byte stream plus its incremental usage tap.
	// Anthropic streams are translated; OpenAI streams pass through.
	WrapStream(body io.ReadCloser) *Stream
	// DecodeNonStream parses a non-streaming 200 body: the OpenAI-shaped
	// chat.completion payload for the client, the normalized usage, and
	// whether the upstream reported usage at all. An unparseable response
	// returns nil plus error (execution unknown). A fully decoded response
	// that cannot be translated faithfully returns metering without Payload
	// plus error: that execution must be settled, never replayed.
	DecodeNonStream(body []byte) (*NonStreamResult, error)
}

// RegisteredAdapters is the ONE source of the protocol→adapter registry:
// cmd/server wires it into routing.NewService, and the multimodal guard test
// (multimodal_guard_test.go) iterates it so a newly registered adapter that
// forgets image handling fails CI instead of silently dropping images.
func RegisteredAdapters() map[domain.Protocol]Adapter {
	return map[domain.Protocol]Adapter{
		domain.ProtocolOpenAIChat:       NewOpenAIChat(),
		domain.ProtocolOpenAIResponses:  NewOpenAIResponses(),
		domain.ProtocolAnthropicMessage: NewAnthropicMessages(),
	}
}

// AdapterForProtocol returns the registered adapter of one protocol. The
// probe surface uses it to pick the PROTOCOL's authentication and version
// headers — the same adapter the dispatcher uses, so a probe never invents
// a header shape the dispatch path would refuse (T9).
func AdapterForProtocol(p domain.Protocol) (Adapter, bool) {
	a, ok := RegisteredAdapters()[p]
	return a, ok
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

// DispatchError describes a failed upstream attempt. A non-zero StatusCode
// is an upstream HTTP rejection (the request WAS received and refused — no
// consumption); a zero-status transport error splits into
// definitely-not-executed (DNS/connect-refused) and unknown-execution
// (timeout/reset after the request may have left the box).
type DispatchError struct {
	RetryAfter string
	StatusCode int
	// Body is the capped upstream error payload (diagnostics only, never
	// relayed verbatim to clients).
	Body string
	// Err is the transport error when StatusCode == 0.
	Err error
	// ExecutedUnknown marks "the upstream may have executed": the
	// reservation must be held for reconciliation, never silently released
	// (设计 §7.2).
	ExecutedUnknown bool
	// NoCooldown marks failures that must NOT feed the 60s retry cooldown
	// （pr-ci 第三轮 FullLifecycleE2E）：凭据解析失败、派发时账号已非
	// active 这类「状态问题」不是上游瞬时故障——冷却 60s 会让管理面
	// reactivate 后账号仍被 cooled map 挡在候选之外（全线 502）。 failover
	// 到下一候选照常，只是不冷却。
	NoCooldown bool
}

func (e *DispatchError) Error() string {
	if e.StatusCode != 0 {
		return fmt.Sprintf("upstream status %d", e.StatusCode)
	}
	return fmt.Sprintf("upstream transport: %v", e.Err)
}

func (e *DispatchError) Unwrap() error { return e.Err }

// Retryable reports whether the failure matches the bounded-retry policy
// (设计 §7.2/任务书: 429/5xx/网络 且未开始客户端输出). Retryability says
// nothing about billing — every attempt is persisted and the customer is
// settled exactly once per request.
func (e *DispatchError) Retryable() bool {
	if e.StatusCode != 0 {
		return e.StatusCode == http.StatusTooManyRequests || e.StatusCode >= 500
	}
	if e.Err == nil {
		return false
	}
	return !IsCanceled(e.Err) // caller-side cancellation is never retried
}

// IsCanceled reports whether err is a caller-side (client disconnect /
// caller deadline) cancellation, as opposed to an upstream-side failure.
func IsCanceled(err error) bool {
	var urlErr *url.Error
	if errors.As(err, &urlErr) && urlErr.Timeout() {
		return false // a timeout is unknown-execution, not cancellation
	}
	return errors.Is(err, context.Canceled)
}

// classifyTransport splits a transport error into definitely-not-executed
// (DNS failure, connection refused — the request never reached a server)
// vs unknown-execution (timeout/reset after the request may have left).
//
// T7 口径：建连超时（deployment.connect_timeout 到期）也归入 unknown —
// 传输层无法区分「连接没建成」与「请求已出去但答复没回来」，而仓库的
// 核心约束是「不确定是否已执行的上游请求不得盲目重放」。因此建连超时
// 的请求进核对（保留预占），不切换候选。
func classifyTransport(err error) (executedUnknown bool) {
	var dnsErr *net.DNSError
	if errors.As(err, &dnsErr) {
		return false
	}
	if errors.Is(err, syscall.ECONNREFUSED) {
		return false
	}
	return true
}

// upstreamErrorBodyCap bounds the error body kept for diagnostics.
const upstreamErrorBodyCap = 8 << 10

// nonStreamBodyCap bounds a buffered non-streaming response. 8 MiB covers
// the model hard-output ceilings while bounding memory per request.
const nonStreamBodyCap = 8 << 20

// EgressChecker re-validates the outbound target at dispatch time (Task 4
// SSRF policy: DNS-rebinding between config time and dial time must not
// smuggle a blocked target through).
type EgressChecker interface {
	ValidateURL(ctx context.Context, rawURL string) error
	ValidateRedirect(ctx context.Context, target string) error
}

// egressDialer is the dial-time half of the egress policy (评审轮1 I4): the
// checker that also validates every candidate IP AT CONNECTION TIME and
// dials only validated addresses. ValidateURL's resolution and the resolver
// answer at dial time can differ (DNS rebinding TOCTOU), so the policy must
// bind to the actual dialed IP. *credentials.EgressValidator implements it;
// test doubles that only implement EgressChecker keep the plain dialer.
type egressDialer interface {
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
}

// NewHTTPClient builds the shared dispatch client. There is deliberately no
// client-level Timeout: stream lifetimes are bounded by the per-request
// context (deployment.RequestTimeout) and the transport keeps explicit
// dial / TLS / response-header deadlines so a silently-hung upstream fails
// in seconds instead of pinning a connection. Redirects re-validate against
// the egress policy (Task 4); when the egress checker also provides a
// policy-binding DialContext, every dialed IP is validated at connection
// time (I4 — covers the first dial AND post-redirect dials alike).
//
// 评审轮2 I1：跨 origin 重定向绝不跟随。Go 的 http.Client 跨主机跳转只剥
// Authorization/Cookie，x-api-key 与 operator 扩展头会被逐字拷给新主机，
// 307/308 还会重发完整请求体（客户 prompt）。返回 ErrUseLastResponse 让
// 3xx 响应体作为上游错误 surfaced（Dispatch 按非 200 处理）。
//
// T7：建连阶段由 deployment.connect_timeout 控制 —— 拨号函数按 ctx 上的
// 建连预算现算一个只覆盖「建连」的截止时间（DNS + TCP connect）。已建立
// 的连接不受它约束（SSE 长流不被截断），请求总时长仍由
// deployment.request_timeout 决定（网关在 attemptCtx 上施加）。
// transport 是共享的**一个**（一个连接池）：绝不每请求新建 transport ——
// 那会按请求速率泄漏连接池。
func NewHTTPClient(egress EgressChecker) *http.Client {
	baseDial := (&net.Dialer{
		KeepAlive: 30 * time.Second,
	}).DialContext
	if egress != nil {
		if ed, ok := egress.(egressDialer); ok {
			baseDial = ed.DialContext
		}
	}
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		timeout := domain.ConnectTimeoutFrom(ctx)
		if timeout <= 0 {
			timeout = domain.DefaultConnectTimeout
		}
		// 拨号 ctx 只在「建连」期间有效：拨号返回后立刻取消（返回的 conn
		// 与 ctx 无绑定），已建立的流不受影响。
		dctx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		return baseDial(dctx, network, addr)
	}
	c := &http.Client{Transport: &http.Transport{
		Proxy:             http.ProxyFromEnvironment,
		DialContext:       dial,
		ForceAttemptHTTP2: true,
		MaxIdleConns:      100,
		// 上游集中在少数几个 host，默认 MaxIdleConnsPerHost=2 会让 keep-alive
		// 形同虚设（每请求重做 TCP+TLS 握手），抬高首 token 延迟。
		MaxIdleConnsPerHost:   64,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		ResponseHeaderTimeout: 15 * time.Minute,
	}}
	c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 {
			return fmt.Errorf("providers: too many redirects")
		}
		// 评审轮2 I1：任一跳转离开初始 origin 即拒绝跟随 —— 上游密钥与
		// operator 扩展头绝不能落进另一台主机（egress IP 策略对所有公网
		// 主机都放行，挡不住凭证外泄）。
		if len(via) > 0 && !sameOrigin(req.URL, via[0].URL) {
			return http.ErrUseLastResponse
		}
		if egress != nil {
			return egress.ValidateRedirect(req.Context(), req.URL.String())
		}
		return nil
	}
	return c
}

// sameOrigin reports whether two URLs share scheme and host (重定向凭证边界).
func sameOrigin(a, b *url.URL) bool {
	return strings.EqualFold(a.Scheme, b.Scheme) && strings.EqualFold(a.Host, b.Host)
}

// Dispatch performs one upstream call. A nil *DispatchResult plus a
// *DispatchError means the attempt failed BEFORE any client output — the
// gateway decides retry vs release vs reconcile from the error's
// Retryable/ExecutedUnknown flags. A BuildPayload failure is a client/shape
// error (*domain.Error with CodeInvalidInput), not an upstream failure.
// A nonnil result plus error is a decoded execution rejected by translation:
// settle its metering once without serving its payload or retrying.
func Dispatch(ctx context.Context, client *http.Client, a Adapter, call *Call) (*DispatchResult, error) {
	payload, err := a.BuildPayload(call)
	if err != nil {
		return nil, err
	}
	// T7：把 deployment 的建连预算挂到 ctx 上 —— transport 的拨号阶段按它
	// 现算一个只覆盖「建连」的截止时间。已建立的流不受它约束（请求总
	// 时长由网关的 request_timeout 决定）。
	ctx = domain.WithConnectTimeout(ctx, call.Deployment.ConnectTimeout)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, EndpointURL(call.Deployment), bytes.NewReader(payload))
	if err != nil {
		return nil, domain.WrapError(domain.CodeInternal, "providers: build upstream request", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Request-Id", call.RequestID)
	authHeaders, err := a.AuthHeaders(call.Auth)
	if err != nil {
		// The adapter does not support this credential kind on its
		// protocol: NOTHING is sent. NoCooldown — a credential/protocol
		// mismatch is a configuration fact, not an upstream hiccup, so the
		// account must not be cooled for it.
		return nil, &DispatchError{Err: err, NoCooldown: true}
	}
	for k, v := range authHeaders {
		req.Header.Set(k, v)
	}
	// Operator-configured headers: validated at write time (Task 4) and
	// re-validated at dispatch so a hand-edited row can never override the
	// auth/tracing boundary.
	if len(call.ExtraHeaders) > 0 {
		if err := domain.ValidateCustomHeaders(call.ExtraHeaders); err != nil {
			return nil, domain.WrapError(domain.CodeInternal,
				"providers: deployment headers violate the gateway boundary", err)
		}
		for k, v := range call.ExtraHeaders {
			req.Header.Set(k, v)
		}
	}

	if err := ctx.Err(); err != nil {
		return nil, &DispatchError{Err: err}
	}
	// Before a connection is obtained cancellation proves no request was
	// sent. Afterwards even a missing response can hide a paid execution.
	var connected atomic.Bool
	req = req.WithContext(httptrace.WithClientTrace(req.Context(), &httptrace.ClientTrace{
		GotConn: func(httptrace.GotConnInfo) { connected.Store(true) },
	}))
	resp, err := client.Do(req)
	if err != nil {
		if IsCanceled(err) {
			return nil, &DispatchError{Err: err, ExecutedUnknown: connected.Load()}
		}
		return nil, &DispatchError{Err: err, ExecutedUnknown: classifyTransport(err)}
	}
	if resp.StatusCode != http.StatusOK {
		defer resp.Body.Close()
		body, _ := io.ReadAll(io.LimitReader(resp.Body, upstreamErrorBodyCap))
		return nil, &DispatchError{StatusCode: resp.StatusCode, Body: string(body), RetryAfter: resp.Header.Get("Retry-After")}
	}

	d := &DispatchResult{UpstreamRequestID: upstreamRequestID(resp)}
	nativeClient := call.ClientProtocol == domain.ProtocolAnthropicMessage ||
		call.ClientProtocol == domain.ProtocolOpenAIResponses
	if call.Request.Stream {
		d.Stream = a.WrapStream(resp.Body)
		if tap, ok := d.Stream.Tap.(*OpenAIUsageTracker); ok && nativeClient {
			// Configure before the caller can read; refusal is a translation
			// failure on native surfaces, not a raw Chat upstream failure.
			tap.rejectRefusal = true
		}
		if call.ClientProtocol == domain.ProtocolAnthropicMessage {
			d.Stream.Tap = &messagesValidationTap{base: d.Stream.Tap}
		}
		return d, nil
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, nonStreamBodyCap+1))
	if err != nil {
		return nil, &DispatchError{Err: err, ExecutedUnknown: true}
	}
	if len(body) > nonStreamBodyCap {
		return nil, &DispatchError{
			Err:             fmt.Errorf("providers: upstream response exceeds %d bytes", nonStreamBodyCap),
			ExecutedUnknown: true,
		}
	}
	ns, err := a.DecodeNonStream(body)
	if err != nil && ns == nil {
		// A 200 we cannot parse: consumption unknown, nothing relayed.
		return nil, &DispatchError{Err: err, ExecutedUnknown: true}
	}
	if ns.hasRefusal && nativeClient {
		ns.Payload = nil
		err = errChatRefusal
	}
	if err == nil && call.ClientProtocol == domain.ProtocolAnthropicMessage {
		v, validationErr := parseCompletion(ns.Payload)
		if validationErr == nil {
			validationErr = validateMessagesCompletion(v)
		}
		if validationErr != nil {
			ns.Payload = nil
			err = validationErr
		}
	}
	d.Payload = ns.Payload
	d.Usage = ns.Usage
	d.UsageRaw = ns.UsageRaw
	d.UsageReported = ns.UsageReported
	d.ContentBytes = ns.ContentBytes
	if d.UpstreamRequestID == "" {
		d.UpstreamRequestID = ns.UpstreamRequestID
	}
	return d, err
}

// DispatchResult is one admitted upstream attempt's live result.
type DispatchResult struct {
	UpstreamRequestID string
	// Stream is set for streaming calls (OpenAI-shaped SSE + usage tap).
	Stream *Stream
	// Non-stream results:
	Payload       []byte
	Usage         domain.UsageBuckets
	UsageRaw      json.RawMessage
	UsageReported bool
	// ContentBytes is the generated answer size for the estimate path.
	ContentBytes int64
}

// NonStreamResult is the adapter's decode of a non-streaming response.
// When returned with an error, only metering and identity are usable;
// Payload is nil because the response cannot be translated faithfully.
type NonStreamResult struct {
	Payload           []byte
	Usage             domain.UsageBuckets
	UsageRaw          json.RawMessage
	UsageReported     bool
	UpstreamRequestID string
	// ContentBytes is the generated answer size (text + reasoning + tool arguments across
	// choices) — the output side of the estimate when the upstream omits
	// usage (与流式 tap 的 ContentBytes 同口径).
	ContentBytes int64
	hasRefusal   bool
}

// upstreamRequestID prefers the conventional response headers; adapters
// fall back to the payload id.
func upstreamRequestID(resp *http.Response) string {
	if id := resp.Header.Get("X-Request-Id"); id != "" {
		return id
	}
	return resp.Header.Get("Request-Id")
}

// EndpointURL joins a deployment's base URL with its protocol path.
func EndpointURL(d *domain.Deployment) string {
	switch d.Protocol {
	case domain.ProtocolAnthropicMessage:
		return strings.TrimSuffix(d.BaseURL, "/") + "/v1/messages"
	case domain.ProtocolOpenAIResponses:
		return strings.TrimSuffix(d.BaseURL, "/") + "/responses"
	default:
		return strings.TrimSuffix(d.BaseURL, "/") + "/chat/completions"
	}
}
