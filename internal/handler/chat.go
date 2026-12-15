package handler

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"

	"github.com/yunhou/users/internal/inference/domain"
	"github.com/yunhou/users/internal/llm"
	"github.com/yunhou/users/internal/middleware"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/service"
)

// The handler depends on service.ChatStreamer (the multi-model ChatService
// and the inference-gateway facade both satisfy it); tests inject a
// hand-rolled mock without a real upstream.

// ChatHandler serves POST /chat — the JWT-authenticated, subscription-gated
// DeepSeek proxy. The upstream SSE stream is relayed verbatim to kaya; every
// non-streaming outcome (auth, validation, access, upstream handshake) is a
// normal JSON error before the stream starts.
//
// accessLog, when non-nil, receives one JSON line per request (success AND
// failure) with user_id, session_id, input messages, output text, status and
// duration — the chat audit trail. Nil disables access logging.
type ChatHandler struct {
	svc       service.ChatStreamer
	accessLog *log.Logger
	// Bound simultaneous large uploads and their in-memory request/response
	// lifetimes separately from the common small-request path.
	largeRequests chan struct{}
}

func NewChatHandler(svc service.ChatStreamer, accessLog *log.Logger) *ChatHandler {
	return &ChatHandler{svc: svc, accessLog: accessLog, largeRequests: make(chan struct{}, 2)}
}

// chatStreamBufSize is the relay chunk size. 32 KiB balances flush latency
// against syscall overhead for the SSE relay loop.
const chatStreamBufSize = 32 << 10

// Keep in sync with every nginx location = /chat.
const chatMaxBodyBytes = 64 << 20

// chatWriteTimeout is the per-response write deadline for /chat streams,
// set via http.ResponseController. Slightly above ChatService's 15m upstream
// timeout so the stream ends by ctx cancellation, never by a write kill.
const chatWriteTimeout = 16 * time.Minute

// chatRawLogCap caps how much of the raw SSE stream is captured for the
// audit log. A typical answer is a few KiB; 256 KiB covers pathological
// outputs while bounding memory per request.
const chatRawLogCap = 256 << 10

// chatAccessEntry is one JSON line of the chat audit log.
type chatAccessEntry struct {
	TS              string              `json:"ts"`
	UserID          string              `json:"user_id"`
	AppID           string              `json:"app_id"`
	SessionID       string              `json:"session_id"`
	Model           string              `json:"model,omitempty"`
	Status          string              `json:"status"` // "ok" | "error" | "disconnected" | "upstream_error"
	Error           string              `json:"error,omitempty"`
	UpstreamStatus  int                 `json:"upstream_status,omitempty"` // real upstream 4xx, when classified
	UpstreamCode    string              `json:"upstream_code,omitempty"`   // service.UpstreamCode*
	MessageCount    int                 `json:"message_count"`
	ToolsCount      int                 `json:"tools_count,omitempty"`
	ThinkingEnabled bool                `json:"thinking_enabled,omitempty"`
	InputBytes      int                 `json:"input_bytes"`
	OutputBytes     int                 `json:"output_bytes"`
	DurationMS      int64               `json:"duration_ms"`
	Input           []model.ChatMessage `json:"input"`
	InputTruncated  bool                `json:"input_truncated,omitempty"`
	Output          string              `json:"output"`
	OutputTruncated bool                `json:"output_truncated,omitempty"`
}

// Acquire only when the body actually exceeds 8 MiB. Small chunked
// requests should never consume a large-upload slot for the life of an SSE.
type chatUpload struct {
	io.Reader
	slots      chan struct{}
	read       int
	held, busy bool
}

func (r *chatUpload) Read(p []byte) (int, error) {
	const threshold = 8 << 20
	if !r.held {
		if r.read >= threshold {
			select {
			case r.slots <- struct{}{}:
				r.held = true
			default:
				r.busy = true
				return 0, errors.New("large upload limit")
			}
		} else {
			p = p[:min(len(p), threshold-r.read)]
		}
	}
	n, err := r.Reader.Read(p)
	r.read += n
	return n, err
}
func (r *chatUpload) release() {
	if r.held {
		<-r.slots
	}
}

// StreamChat handles POST /chat.
func (h *ChatHandler) StreamChat(c *gin.Context) {
	started := time.Now()
	userID := c.GetString(middleware.ContextUserID)
	appID := c.GetString(middleware.ContextAppID)

	// The global http.Server.WriteTimeout (25s) is an absolute deadline set
	// once per request — it would hard-cut a stream that legitimately runs
	// longer. Give this response its own, chat-sized write deadline instead:
	// slightly above chatUpstreamTimeout (15m) so the stream ends by timeout
	// cancellation, never by a mid-stream write kill. SetWriteDeadline only
	// fails when a wrapper hides the underlying connection — log it, because
	// then the 25s WriteTimeout silently comes back into force.
	rc := http.NewResponseController(c.Writer)
	if err := rc.SetWriteDeadline(time.Now().Add(chatWriteTimeout)); err != nil && !errors.Is(err, http.ErrNotSupported) {
		log.Printf("chat: set write deadline: %v", err)
	}

	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, chatMaxBodyBytes)
	reader := &chatUpload{Reader: c.Request.Body, slots: h.largeRequests}
	defer reader.release()

	var req model.ChatRequest
	decoder := json.NewDecoder(reader)
	err := decoder.Decode(&req)
	if err == nil {
		err = decoder.Decode(new(json.RawMessage))
		if err != io.EOF {
			err = errors.New("invalid trailing data")
		} else {
			err = nil
		}
	}
	if reader.busy {
		c.Header("Retry-After", "2")
		writeChatError(c, 429, "too many large chat requests", nil)
		return
	}
	if err != nil {
		// Fixed client message: err.Error() would reflect binding/struct
		// internals to the caller.
		h.logAccess(started, userID, appID, req.Model, req, "error", "invalid request body", "", nil)
		writeChatError(c, http.StatusBadRequest, "invalid request body", nil)
		return
	}
	if msg := validateChatMessages(req.Messages); msg != "" {
		h.logAccess(started, userID, appID, req.Model, req, "error", msg, "", nil)
		writeChatError(c, http.StatusBadRequest, msg, nil)
		return
	}
	if len(req.SessionID) > model.ChatMaxSessionIDLen {
		h.logAccess(started, userID, appID, req.Model, req, "error", "session_id too long", "", nil)
		writeChatError(c, http.StatusBadRequest, "session_id too long", nil)
		return
	}
	if len(req.Model) > model.ChatMaxModelLen {
		h.logAccess(started, userID, appID, req.Model, req, "error", "model id too long", "", nil)
		writeChatError(c, http.StatusBadRequest, "model id too long", nil)
		return
	}
	if msg := validateChatTools(req.Tools); msg != "" {
		h.logAccess(started, userID, appID, req.Model, req, "error", msg, "", nil)
		writeChatError(c, http.StatusBadRequest, msg, nil)
		return
	}

	if (req.MaxTokens != nil && *req.MaxTokens <= 0) || (req.MaxCompletionTokens != nil && *req.MaxCompletionTokens <= 0) ||
		(req.ReasoningEffort != "" && req.ReasoningEffort != "none" && !domain.ValidReasoningEffort(req.ReasoningEffort)) {
		h.logAccess(started, userID, appID, req.Model, req, "error", "invalid chat parameters", "", nil)
		writeChatError(c, 400, "invalid chat parameters", nil)
		return
	}
	ctx, cancel := context.WithTimeout(c.Request.Context(), 15*time.Minute)
	defer cancel()
	resp, route, err := h.svc.Chat(ctx, userID, appID, req)
	if err != nil {
		status, msg := chatErrorMapping(err)
		var rej *service.ChatUpstreamRejection
		errors.As(err, &rej)
		if errors.Is(err, service.ErrChatNotReady) {
			// Retry-After 取 5s：短于 chatLimiter refill,避免重试风暴放大。
			c.Header("Retry-After", "5")
		} else {
			var rateErr *service.ChatRateError
			if status == http.StatusTooManyRequests {
				c.Header("Retry-After", "1")
				if errors.As(err, &rateErr) && rateErr.RetryAfter != "" {
					c.Header("Retry-After", rateErr.RetryAfter)
				}
			}
			var lim *service.ChatLimitError
			if errors.As(err, &lim) && lim.Code == "rate_limited" && lim.RetryAfterSeconds > 0 {
				c.Header("Retry-After", strconv.Itoa(lim.RetryAfterSeconds))
			}
		}
		h.logAccess(started, userID, appID, routeModel(route, req.Model), req, "error", msg, "", rej)
		writeChatServiceError(c, status, msg, err, rej)
		return
	}
	defer resp.Body.Close()

	if !req.Streaming() {
		h.completion(c, resp, route, started, userID, appID, req)
		return
	}
	c.Status(http.StatusOK)
	c.Header("Content-Type", "text/event-stream")
	c.Header("Cache-Control", "no-cache")
	// Disable nginx response buffering for this stream (honored when nginx
	// sits in front, see deploy/nginx.conf) — without it SSE chunks are
	// held until the proxy buffer fills and the typewriter UX is lost.
	c.Header("X-Accel-Buffering", "no")

	var dst flushWriter = c.Writer
	if bytes.Equal(req.StreamOptions["include_usage"], []byte("false")) {
		dst = &hideUsageWriter{flushWriter: c.Writer}
	}
	raw, result, usage := relayChatSSE(dst, resp.Body)
	if result == chatRelayUpstreamBroke {
		// Upstream died mid-stream (no [DONE] relayed): a clean EOF here
		// would make kaya render the partial answer as complete. Inject an
		// in-stream error event (kaya parses the error key) before ending
		// the response. Bytes already relayed are untouched; a write error
		// means the client is also gone, which changes nothing.
		_, _ = io.WriteString(c.Writer, "\n\n"+chatUpstreamBrokeEvent)
		c.Writer.Flush()
	}
	output := extractChatOutput(raw)
	status := "ok"
	errMsg := ""
	switch result {
	case chatRelayClientGone:
		// Client disconnected mid-stream — the captured output is a partial
		// answer; record it as such so the audit trail can't be mistaken
		// for a completed exchange.
		status = "disconnected"
	case chatRelayUpstreamBroke:
		// Upstream broke mid-stream (connection error or the 15m upstream
		// timeout) — also a partial answer, but the cause is on the
		// DeepSeek side, which an operator wants to distinguish from a
		// user closing their tab.
		status = "upstream_error"
		errMsg = "upstream stream interrupted"
	}
	// Meter the upstream spend. Usage tokens come from the relay's
	// incremental tracker (OpenAI usage chunks, requested via stream_options;
	// synthesized by the Anthropic translator), so metering is independent of
	// the capped audit capture and of how the relay ended: a client
	// disconnect or an upstream break mid-stream still records every usage
	// chunk read from upstream. context.WithoutCancel: the request ctx is
	// already cancelled when the client disconnected mid-stream, but the
	// consumed tokens are a real spend and must still be recorded.
	h.record(c, route, started, userID, appID, req, status, errMsg, output, usage)
}

func (h *ChatHandler) completion(c *gin.Context, resp *http.Response, route *service.ChatRoute, started time.Time, userID, appID string, req model.ChatRequest) {
	data, err := service.ReadCompletion(resp.Body)
	var result struct {
		Object  string `json:"object"`
		Choices []struct {
			Message *struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
		Usage *struct {
			Prompt     int `json:"prompt_tokens"`
			Completion int `json:"completion_tokens"`
		} `json:"usage"`
	}
	if err != nil || json.Unmarshal(data, &result) != nil || result.Object != "chat.completion" || len(result.Choices) == 0 || result.Choices[0].Message == nil {
		msg := service.ErrChatUpstreamError.Error()
		writeChatError(c, http.StatusBadGateway, msg, nil)
		h.record(c, route, started, userID, appID, req, "upstream_error", msg, "", llm.StreamUsage{})
		return
	}
	var usage llm.StreamUsage
	if result.Usage != nil {
		usage = llm.StreamUsage{InputTokens: result.Usage.Prompt, OutputTokens: result.Usage.Completion, OK: true}
	} else {
		// Preserve valid completions from providers omitting usage. Reuse
		// the gateway's settlement estimate and mark the fallback explicitly.
		usage = service.EstimateCompletionUsage(req, data)
		var resultFields map[string]json.RawMessage
		_ = json.Unmarshal(data, &resultFields)
		resultFields["usage"], _ = json.Marshal(map[string]any{"prompt_tokens": usage.InputTokens, "completion_tokens": usage.OutputTokens, "total_tokens": usage.InputTokens + usage.OutputTokens, "estimated": true})
		data, _ = json.Marshal(resultFields)
	}
	c.Header("Content-Type", "application/json")
	status := "ok"
	if _, err := c.Writer.Write(data); err != nil {
		status = "disconnected"
	}
	h.record(c, route, started, userID, appID, req, status, "", result.Choices[0].Message.Content, usage)
}

func (h *ChatHandler) record(c *gin.Context, route *service.ChatRoute, started time.Time, userID, appID string, req model.ChatRequest, status, errMsg, output string, usage llm.StreamUsage) {
	if route != nil {
		usageCtx, usageCancel := context.WithTimeout(context.WithoutCancel(c.Request.Context()), 5*time.Second)
		h.svc.RecordUsage(usageCtx, userID, appID, route, status, usage.InputTokens, usage.OutputTokens)
		usageCancel()
	}
	h.logAccess(started, userID, appID, routeModel(route, req.Model), req, status, errMsg, output, nil)
}

// routeModel prefers the resolved (effective) model over the raw client
// value so the audit log shows what actually served the request.
func routeModel(route *service.ChatRoute, fallback string) string {
	if route != nil {
		return route.LogicalModel
	}
	return fallback
}

// GetModels handles GET /chat/models: the catalog models the caller's plan
// may use, for kaya's model picker. Unlike StreamChat this is a plain JSON
// endpoint under the global 20s timeout (AllowedModels bounds its DB reads
// with chatAccessTimeout internally).
func (h *ChatHandler) GetModels(c *gin.Context) {
	userID := c.GetString(middleware.ContextUserID)
	appID := c.GetString(middleware.ContextAppID)
	models, err := h.svc.AllowedModels(c.Request.Context(), userID, appID)
	if err != nil {
		status, msg := chatErrorMapping(err)
		writeChatServiceError(c, status, msg, err, nil)
		return
	}
	c.JSON(http.StatusOK, gin.H{"code": 0, "data": gin.H{"models": models}})
}

// chatErrorMapping converts a StreamChat error into (HTTP status, safe
// client message). Internal details (upstream URL, raw upstream body) are
// logged server-side by the caller's error branches; the only upstream
// detail that reaches the client is the sanitized, classified
// ChatUpstreamRejection surfaced via writeChatError's data field.
func chatErrorMapping(err error) (int, string) {
	switch {
	case errors.Is(err, service.ErrChatNotReady):
		return http.StatusServiceUnavailable, service.ErrChatNotReady.Error()
	case errors.Is(err, service.ErrChatConfigUnavailable):
		// 服务端配置不可用（目录里没有可调度路由 / 策略带未实现的模式）：
		// 503 + 明确文案，**不承诺 Retry-After** —— 配置不会自愈，重试没有
		// 意义（与 ErrChatNotReady 的 5s 退避提示严格分开）。
		return http.StatusServiceUnavailable, service.ErrChatConfigUnavailable.Error()
	case errors.Is(err, service.ErrChatNotEnabled):
		return http.StatusNotFound, service.ErrChatNotEnabled.Error()
	case errors.Is(err, service.ErrChatNoAccess):
		return http.StatusForbidden, service.ErrChatNoAccess.Error()
	case errors.Is(err, service.ErrChatRequestLimited):
		// 本地限制拒绝（业务速率 / 并发 / 额度 / 余额）：请求从未出站，
		// 说明必须说清是哪一类限制 —— 不能沿用上游 429 的文案。
		log.Printf("chat: request rejected by a usage limit: %v", err)
		var lim *service.ChatLimitError
		if errors.As(err, &lim) {
			return http.StatusTooManyRequests, lim.Error()
		}
		return http.StatusTooManyRequests, service.ErrChatRequestLimited.Error()
	case errors.Is(err, service.ErrChatConcurrencyLimited):
		// 单用户并发流上限（2026-10 审计加固）——放在 ErrChatRateLimited
		// 之前：ChatConcurrencyLimitError 的 Unwrap 同时匹配两者。
		return http.StatusTooManyRequests, service.ErrChatConcurrencyLimited.Error()
	case errors.Is(err, service.ErrChatRateLimited):
		log.Printf("chat: upstream rate limited: %v", err)
		return http.StatusTooManyRequests, service.ErrChatRateLimited.Error()
	case errors.Is(err, service.ErrChatUpstreamRejected):
		// Upstream 4xx (≠429) — permanent; retrying the same request will
		// fail again, so the message must not invite a retry.
		log.Print("chat: upstream rejected")
		return http.StatusBadGateway, service.ErrChatUpstreamRejected.Error()
	case errors.Is(err, service.ErrChatUpstreamError):
		log.Print("chat: upstream error")
		return http.StatusBadGateway, service.ErrChatUpstreamError.Error()
	case errors.Is(err, service.ErrChatUnknownModel):
		return http.StatusBadRequest, service.ErrChatUnknownModel.Error()
	case errors.Is(err, service.ErrChatModelNotAllowed):
		return http.StatusForbidden, service.ErrChatModelNotAllowed.Error()
	case errors.Is(err, service.ErrChatRequestShape):
		return http.StatusBadRequest, service.ErrChatRequestShape.Error()
	case errors.Is(err, service.ErrChatModelNoVision):
		return http.StatusBadRequest, service.ErrChatModelNoVision.Error()
	case errors.Is(err, service.ErrChatCapabilityUnsupported):
		// T8: 能力不兼容（无部署能承载图片/推理档位）—— 400，零出站。
		return http.StatusBadRequest, service.ErrChatCapabilityUnsupported.Error()
	default:
		log.Printf("chat: internal error (%T)", err)
		return http.StatusInternalServerError, "internal error"
	}
}

// logAccess appends one chatAccessEntry line to the audit log, if enabled.
// Output text is truncated for the log so a single pathological reply can't
// balloon the file. OutputBytes always reflects the REAL output length
// (before truncation) so cost analysis isn't skewed by the log cap; the
// same real-bytes rule holds for InputBytes, which counts content AND
// reasoning even though the logged input is cut. Two input truncations
// apply on every line: content is capped per message at chatInputLogCap
// (PII 收敛：成功行曾原样镜像完整 prompt，2026-10 安全审计后统一截断），
// and reasoning_content is capped at chatReasoningLogCap — thinking traces
// are bounded only by the body cap and would otherwise dominate the log.
func (h *ChatHandler) logAccess(started time.Time, userID, appID, modelID string, req model.ChatRequest, status, errMsg, output string, rej *service.ChatUpstreamRejection) {
	if h.accessLog == nil {
		return
	}
	modelID = logField(modelID, model.ChatMaxModelLen)
	realBytes := len(output)
	output, truncated := truncateChatOutput(redactImage(output))
	input, inputTruncated := auditMessages(req.Messages)
	entry := chatAccessEntry{
		TS:              started.Format(time.RFC3339),
		UserID:          userID,
		AppID:           appID,
		SessionID:       logField(req.SessionID, model.ChatMaxSessionIDLen),
		Model:           modelID,
		Status:          status,
		Error:           errMsg,
		MessageCount:    len(req.Messages),
		ToolsCount:      len(req.Tools),
		ThinkingEnabled: req.ThinkingEnabled != nil && *req.ThinkingEnabled,
		InputBytes:      chatTotalBytes(req.Messages),
		OutputBytes:     realBytes,
		DurationMS:      time.Since(started).Milliseconds(),
		Input:           input,
		InputTruncated:  inputTruncated,
		Output:          output,
		OutputTruncated: truncated,
	}
	if rej != nil {
		entry.UpstreamStatus = rej.Status
		entry.UpstreamCode = rej.Code
	}
	b, err := json.Marshal(entry)
	if err != nil {
		return // log.Logger swallows write errors; don't fail the request for auditing
	}
	h.accessLog.Println(string(b))
}

// Redact the whole field, including malformed or truncated data URIs. This
// also covers echoed data in tool arguments, reasoning and upstream output.
func redactImage(s string) string {
	lower := strings.ToLower(s)
	if strings.Contains(lower, "data:image") || strings.Contains(lower, ";base64,") {
		return "[image omitted]"
	}
	return s
}

func logField(s string, limit int) string {
	s = redactImage(s)
	if cut, ok := truncateUTF8(s, limit); ok {
		return cut + "…"
	}
	return s
}

func auditMessages(messages []model.ChatMessage) ([]model.ChatMessage, bool) {
	const maxLoggedMessages = 32
	const maxCalls = 16
	cut := len(messages) > maxLoggedMessages
	input := append([]model.ChatMessage(nil), messages[:min(len(messages), maxLoggedMessages)]...)
	for i := range input {
		m := &input[i]
		m.Content = redactImage(m.Content)
		if m.HasImages() {
			m.Content += " [image omitted]"
		}
		m.ContentParts = nil
		m.ReasoningContent = redactImage(m.ReasoningContent)
		m.Role = logField(m.Role, 32)
		m.Name = logField(m.Name, 64)
		m.ToolCallID = logField(m.ToolCallID, 128)
		if m.Refusal != nil {
			v := logField(*m.Refusal, chatInputLogCap)
			m.Refusal = &v
		}
		n := min(maxCalls, len(m.ToolCalls))
		cut = cut || n < len(m.ToolCalls)
		m.ToolCalls = append([]model.ToolCall(nil), m.ToolCalls[:n]...)
		for j := range m.ToolCalls {
			tc := &m.ToolCalls[j]
			tc.ID = logField(tc.ID, 128)
			tc.Type = logField(tc.Type, 32)
			tc.Function.Name = logField(tc.Function.Name, 64)
			// Arguments can encode an arbitrarily nested, escaped image URI.
			if tc.Function.Arguments != "" {
				tc.Function.Arguments = "[arguments omitted]"
			}
		}
	}
	input, contentCut := truncateChatInput(input)
	input, reasoningCut := capChatReasoning(input)
	return input, cut || contentCut || reasoningCut
}

// chatTotalBytes sums message content + reasoning + image_url lengths in
// bytes (len() —
// CJK content counts ~3 bytes per rune; the field names say bytes, not
// chars). reasoning_content counts because it is billed upstream input on
// thinking-mode continuations; this metric feeds cost analysis, so it must
// reflect the REAL request size even when the logged input is truncated.
func chatTotalBytes(messages []model.ChatMessage) int {
	total := 0
	for _, m := range messages {
		total += len(m.Content) + len(m.ReasoningContent)
		for _, p := range m.ContentParts {
			if p.ImageURL != nil {
				total += len(p.ImageURL.URL)
			}
		}
	}
	return total
}

// chatOutputLogCap bounds the output text stored in one audit line.
const chatOutputLogCap = 64 << 10

// chatInputLogCap bounds each message's content in EVERY audit line. The
// per-message cap started as an error-line-only defence (error lines log
// unvalidated content whose size is what validation rejected); the 2026-10
// security audit moved it to all lines — success lines mirroring full
// prompts made the audit file a complete PII transcript.
const chatInputLogCap = 1 << 10

// chatReasoningLogCap bounds each message's reasoning_content in EVERY audit
// line. Thinking traces are model-internal text bounded only by the request
// body cap (they bypass the per-message content budgets), so mirroring them
// in full would balloon the log; a 1 KiB sample is enough to debug relay
// issues. The real byte count still lands in input_bytes via chatTotalBytes.
const chatReasoningLogCap = 1 << 10

// truncateChatOutput cuts s at chatOutputLogCap on a UTF-8 rune boundary.
func truncateChatOutput(s string) (string, bool) {
	return truncateUTF8(s, chatOutputLogCap)
}

// truncateChatInput caps every message's content at chatInputLogCap for
// audit lines. Returns the (possibly copied) slice and whether
// any content was cut. Cutting only replaces Content — the turn's other
// relay fields (reasoning_content, tool_calls, tool_call_id) are preserved
// so the audit line still shows the real message shape.
func truncateChatInput(messages []model.ChatMessage) ([]model.ChatMessage, bool) {
	truncated := false
	out := messages
	for i, m := range messages {
		if len(m.Content) > chatInputLogCap {
			if !truncated {
				// First cut: copy the slice so the caller's request is untouched.
				out = make([]model.ChatMessage, len(messages))
				copy(out, messages[:i])
			}
			cut, _ := truncateUTF8(m.Content, chatInputLogCap)
			cutMsg := m
			cutMsg.Content = cut
			out[i] = cutMsg
			truncated = true
		} else if truncated {
			out[i] = m
		}
	}
	return out, truncated
}

// capChatReasoning caps every message's reasoning_content at
// chatReasoningLogCap for audit lines (all paths — reasoning bypasses the
// content size budgets, so it needs its own log cap). Returns the (possibly
// copied) slice and whether any reasoning was cut.
func capChatReasoning(messages []model.ChatMessage) ([]model.ChatMessage, bool) {
	capped := false
	out := messages
	for i, m := range messages {
		if len(m.ReasoningContent) > chatReasoningLogCap {
			if !capped {
				// First cut: copy the slice so the caller's request is untouched.
				out = make([]model.ChatMessage, len(messages))
				copy(out, messages[:i])
			}
			cut, _ := truncateUTF8(m.ReasoningContent, chatReasoningLogCap)
			cutMsg := m
			cutMsg.ReasoningContent = cut
			out[i] = cutMsg
			capped = true
		} else if capped {
			out[i] = m
		}
	}
	return out, capped
}

// truncateUTF8 cuts s at cap bytes on a UTF-8 rune boundary — a byte-slice
// cut could split a multi-byte character, which json.Marshal would silently
// replace with U+FFFD and corrupt the logged text.
func truncateUTF8(s string, cap int) (string, bool) {
	if len(s) <= cap {
		return s, false
	}
	cut := cap
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], true
}

// chatRelayResult reports how an SSE relay ended, so the audit trail can
// distinguish a completed answer from a client disconnect and from an
// upstream break (connection error or the 15m upstream timeout) — the last
// is the one an operator needs to notice.
type chatRelayResult int

const (
	chatRelayOK            chatRelayResult = iota // clean end of stream
	chatRelayClientGone                           // write to the client failed (disconnect)
	chatRelayUpstreamBroke                        // upstream read failed mid-stream
)

// chatUpstreamBrokeEvent is the SSE event injected client-side when the
// upstream stream breaks mid-answer, so kaya sees an explicit error instead
// of a [DONE]-less clean EOF it would render as a completed answer.
const chatUpstreamBrokeEvent = "data: {\"error\":{\"message\":\"upstream stream interrupted\"}}\n\n"

// flushWriter is the slice of gin.ResponseWriter the relay needs, declared
// so tests can drive the relay with hand-rolled fakes.
type flushWriter interface {
	io.Writer
	http.Flusher
}

// relayChatSSE streams the upstream body to the client, flushing after every
// chunk, captures up to chatRawLogCap bytes of the raw SSE stream for the
// audit log, and incrementally tracks the stream's usage object for metering.
// The tracker is fed from the upstream read, BEFORE the client write: spent
// tokens count even when the client has already disconnected, and even when
// the usage chunk lands past the capture cap or the stream ends abnormally.
// The result reports how the relay ended (see chatRelayResult).
func relayChatSSE(w flushWriter, body io.Reader) ([]byte, chatRelayResult, llm.StreamUsage) {
	buf := make([]byte, chatStreamBufSize)
	var captured bytes.Buffer
	var tracker llm.UsageTracker
	for {
		n, readErr := body.Read(buf)
		if n > 0 {
			tracker.Feed(buf[:n])
			if _, writeErr := w.Write(buf[:n]); writeErr != nil {
				return captured.Bytes(), chatRelayClientGone, tracker.Usage() // client gone — stop relaying
			}
			w.Flush()
			if captured.Len() < chatRawLogCap {
				remaining := chatRawLogCap - captured.Len()
				if n >= remaining {
					captured.Write(buf[:remaining])
				} else {
					captured.Write(buf[:n])
				}
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) && tracker.Terminal() {
				return captured.Bytes(), chatRelayOK, tracker.Usage() // clean end of stream
			}
			return captured.Bytes(), chatRelayUpstreamBroke, tracker.Usage() // upstream broke mid-stream
		}
	}
}

// Only audit the decoded content of complete JSON events. Raw SSE may
// contain escaped or fragmented image URIs, including in provider errors.
func extractChatOutput(raw []byte) string {
	var sb strings.Builder

	for _, event := range strings.Split(string(raw), "\n") {
		line := strings.TrimSpace(event)
		if !strings.HasPrefix(line, "data:") {
			continue
		}

		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "[DONE]" {
			break
		}
		var chunk struct {
			Choices []struct {
				Delta struct {
					Content string `json:"content"`
				} `json:"delta"`
			} `json:"choices"`
		}
		if json.Unmarshal([]byte(payload), &chunk) == nil && len(chunk.Choices) > 0 {

			sb.WriteString(chunk.Choices[0].Delta.Content)
		}
	}
	return sb.String()
}

// validateChatMessages enforces the abuse bounds from model/chat.go. Returns
// an empty string when valid, otherwise a human-readable reason.
func validateChatMessages(messages []model.ChatMessage) string {
	if len(messages) == 0 {
		return "messages is required"
	}
	if len(messages) > model.ChatMaxMessages {
		return "too many messages"
	}
	for _, m := range messages {
		switch m.Role {
		case "system", "developer", "user", "assistant", "tool":
		default:
			return "invalid message role"
		}
		for _, p := range m.ContentParts {
			if p.Type != "image_url" {
				continue
			}
			if m.Role != "user" && m.Role != "tool" {
				return "image parts are only allowed in user and tool messages"
			}
			if p.ImageURL == nil {
				return "invalid image_url"
			}
			if msg := validateChatImageURL(p.ImageURL.URL); msg != "" {
				return msg
			}
		}
	}
	return ""
}

// validateChatImageURL accepts an http(s) URL (the upstream fetches it — this
// server never does) or a data:image/<allowlisted>;base64 URI whose decoded
// magic bytes match the declared type. Returns "" when valid.
func validateChatImageURL(u string) string {
	if !strings.HasPrefix(u, "data:") {
		parsed, err := url.Parse(u)
		if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
			return "invalid image_url"
		}
		return ""
	}
	mt, data, ok := model.ParseDataImageURI(u)
	if !ok || !model.IsAllowedImageMediaType(mt) || len(data) == 0 {
		return "invalid image_url"
	}
	// Magic-bytes check: decode only the first 24 base64 chars (18 bytes —
	// covers PNG/JPEG/GIF/WEBP signatures), never the whole image. The
	// declared type must agree with the sniffed one (jpg ≡ jpeg). An
	// undecodable payload is a malformed data URI ("invalid image_url");
	// decoded bytes that match no/the wrong signature are "invalid image
	// data".
	prefix := data
	if len(prefix) > 24 {
		prefix = prefix[:24]
	}
	raw, err := base64.StdEncoding.DecodeString(prefix)
	if err != nil {
		return "invalid image_url"
	}
	sniffed := model.SniffImageMediaType(raw)
	if sniffed == "" || sniffed != normalizeImageMediaType(mt) {
		return "invalid image data"
	}
	return ""
}

func normalizeImageMediaType(mt string) string {
	if mt == "image/jpg" {
		return "image/jpeg"
	}
	return mt
}

// validateChatTools enforces the abuse bounds on the optional tools array.
// Returns an empty string when valid, otherwise a human-readable reason.
// The tools themselves are opaque JSON — the server never parses them.
func validateChatTools(tools []json.RawMessage) string {
	if len(tools) == 0 {
		return ""
	}
	if len(tools) > model.ChatMaxTools {
		return "too many tools"
	}
	for _, t := range tools {
		// 元素必须是 JSON 对象(工具 schema):`null`/`123`/`"str"`/`[]` 等
		// 合法但非对象的值会透传上游 → 上游 400 → 客户端得到语义模糊的
		// 502。json.Valid + 首字符检查:ShouldBindJSON 已保证 body 合法,
		// json.Valid 对已解析元素恒 true,作为解析路径变化的深层防御;
		// 首字符 `{` 是实际生效的对象性检查。
		if !json.Valid(t) {
			return "invalid tool definition"
		}
		trimmed := bytes.TrimSpace(t)
		if len(trimmed) == 0 || trimmed[0] != '{' {
			return "invalid tool definition"
		}
	}
	return ""
}

func writeChatServiceError(c *gin.Context, status int, message string, err error, rej *service.ChatUpstreamRejection) {
	if status == http.StatusForbidden {
		c.JSON(status, gin.H{"code": status, "data": nil, "message": message, "reason": service.ChatForbiddenReason(err)})
		return
	}
	writeChatError(c, status, message, rej)
}

// writeChatError emits the standard {"code","data","message"} error shape.
// A structured upstream rejection additionally fills data with
// upstream_status/upstream_code/upstream_message so clients can distinguish
// the failure class; message stays the fixed sentinel text for
// backwards compatibility.
func writeChatError(c *gin.Context, status int, message string, rej *service.ChatUpstreamRejection) {
	var data any
	if rej != nil {
		data = gin.H{
			"upstream_status":  rej.Status,
			"upstream_code":    rej.Code,
			"upstream_message": rej.Message,
		}
	}
	c.JSON(status, gin.H{"code": status, "data": data, "message": message})
}

// hideUsageWriter suppresses only the optional, empty-choices usage line.
// The relay and gateway still meter it. Keep whitespace and unrecognized
// events byte-for-byte and never buffer an arbitrarily long content delta.
type hideUsageWriter struct {
	flushWriter
	line        []byte
	passthrough bool
}

func (w *hideUsageWriter) Write(p []byte) (int, error) {
	size := len(p)
	for len(p) > 0 {
		end := bytes.IndexByte(p, '\n') + 1
		complete := end > 0
		if !complete {
			end = len(p)
		}
		if w.passthrough || len(w.line)+end > 64<<10 {
			if len(w.line) > 0 {
				if _, err := w.flushWriter.Write(w.line); err != nil {
					return 0, err
				}
				w.line = nil
			}
			if _, err := w.flushWriter.Write(p[:end]); err != nil {
				return 0, err
			}
			w.passthrough = !complete
		} else {
			w.line = append(w.line, p[:end]...)
			if complete {
				if !usageOnly(w.line) {
					if _, err := w.flushWriter.Write(w.line); err != nil {
						return 0, err
					}
				}
				w.line = w.line[:0]
			}
		}
		p = p[end:]
	}
	return size, nil
}

func usageOnly(line []byte) bool {
	if !bytes.HasPrefix(line, []byte("data:")) || !bytes.Contains(line, []byte(`"usage"`)) {
		return false
	}
	var chunk struct {
		Choices []json.RawMessage `json:"choices"`
		Usage   *struct{}         `json:"usage"`
	}
	return json.Unmarshal(line[5:], &chunk) == nil && chunk.Choices != nil && len(chunk.Choices) == 0 && chunk.Usage != nil
}
