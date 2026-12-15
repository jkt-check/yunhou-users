package handler

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/gin-gonic/gin"

	"github.com/yunhou/users/internal/llm"
	"github.com/yunhou/users/internal/middleware"
	"github.com/yunhou/users/internal/model"
	"github.com/yunhou/users/internal/service"
)

// streamFunc is the mock StreamChat signature (kept named so mock field
// declarations stay readable).
type streamFunc func(ctx context.Context, userID, appID, logicalModel string, messages []model.ChatMessage, tools []json.RawMessage, thinkingEnabled *bool) (*http.Response, *service.ChatRoute, error)

// usageCall records one RecordUsage invocation for assertions.
type usageCall struct {
	userID, appID, status string
	route                 *service.ChatRoute
	inputTokens           int
	outputTokens          int
}

// mockChatStreamer implements chatStreamer with injectable results.
type mockChatStreamer struct {
	streamFn      streamFunc
	usageEvents   []usageCall
	allowedModels []service.ChatModelInfo
	allowedErr    error
}

func (m *mockChatStreamer) Chat(ctx context.Context, userID, appID string, r model.ChatRequest) (*http.Response, *service.ChatRoute, error) {
	return m.streamFn(ctx, userID, appID, r.Model, r.Messages, r.Tools, r.ThinkingEnabled)
}

func (m *mockChatStreamer) RecordUsage(_ context.Context, userID, appID string, route *service.ChatRoute, status string, inputTokens, outputTokens int) {
	m.usageEvents = append(m.usageEvents, usageCall{userID: userID, appID: appID, status: status, route: route, inputTokens: inputTokens, outputTokens: outputTokens})
}

func (m *mockChatStreamer) AllowedModels(_ context.Context, _, _ string) ([]service.ChatModelInfo, error) {
	return m.allowedModels, m.allowedErr
}

// chatCall captures one StreamChat invocation for assertions.
type chatCall struct {
	userID, appID, logicalModel string
	messages                    []model.ChatMessage
	tools                       []json.RawMessage
	thinkingEnabled             *bool
}

// sseResp builds a streaming upstream response carrying sse.
func sseResp(sse string) *http.Response {
	return &http.Response{
		StatusCode: http.StatusOK,
		Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
		Body:       io.NopCloser(strings.NewReader(sse)),
	}
}

// streamReply returns a streamFn that records the call into got (when
// non-nil) and replies with a 200 SSE response carrying sse plus a resolved
// route, mimicking a successful upstream call.
func streamReply(sse string, got *chatCall) streamFunc {
	return func(_ context.Context, userID, appID, logicalModel string, messages []model.ChatMessage, tools []json.RawMessage, thinkingEnabled *bool) (*http.Response, *service.ChatRoute, error) {
		if got != nil {
			*got = chatCall{userID: userID, appID: appID, logicalModel: logicalModel, messages: messages, tools: tools, thinkingEnabled: thinkingEnabled}
		}
		return sseResp(sse), &service.ChatRoute{LogicalModel: "deepseek-flash"}, nil
	}
}

// streamFails returns a streamFn that fails with err before any upstream
// response exists (no route either — the resolution-never-happened shape,
// e.g. unknown model).
func streamFails(err error) streamFunc {
	return func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		return nil, nil, err
	}
}

// streamFailsWithRoute returns a streamFn that fails with err AFTER model
// resolution, carrying the resolved route like the real services do per the
// ChatStreamer contract (the audit line attributes the failure to the
// effective model).
func streamFailsWithRoute(err error, route *service.ChatRoute) streamFunc {
	return func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		return nil, route, err
	}
}

// chatTestRouter wires a ChatHandler behind a fake JWT identity
// (user_id/app_id set directly) and returns the router + mock.
func chatTestRouter(svc *mockChatStreamer) (*gin.Engine, *mockChatStreamer) {
	gin.SetMode(gin.TestMode)
	h := NewChatHandler(svc, nil)
	r := gin.New()
	r.POST("/chat", func(c *gin.Context) {
		c.Set(middleware.ContextUserID, "u-1")
		c.Set(middleware.ContextAppID, "yunhou-website")
		h.StreamChat(c)
	})
	return r, svc
}

// chatTestRouterWithLog wires the same handler with an in-memory access log
// and returns the router + log buffer.
func chatTestRouterWithLog(svc *mockChatStreamer) (*gin.Engine, *bytes.Buffer) {
	gin.SetMode(gin.TestMode)
	var buf bytes.Buffer
	h := NewChatHandler(svc, log.New(&buf, "", 0))
	r := gin.New()
	r.POST("/chat", func(c *gin.Context) {
		c.Set(middleware.ContextUserID, "u-1")
		c.Set(middleware.ContextAppID, "yunhou-website")
		h.StreamChat(c)
	})
	return r, &buf
}

// chatModelsTestRouter wires GetModels (GET /chat/models) behind the same
// fake JWT identity.
func chatModelsTestRouter(svc *mockChatStreamer) *gin.Engine {
	gin.SetMode(gin.TestMode)
	h := NewChatHandler(svc, nil)
	r := gin.New()
	r.GET("/chat/models", func(c *gin.Context) {
		c.Set(middleware.ContextUserID, "u-1")
		c.Set(middleware.ContextAppID, "yunhou-website")
		h.GetModels(c)
	})
	return r
}

func performChatRequest(r *gin.Engine, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/chat", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	return w
}

func TestChatHandler_LocalRateRetryAfter(t *testing.T) {
	for _, tc := range []struct {
		seconds int
		want    string
	}{{17, "17"}, {0, "1"}, {-1, "1"}} {
		t.Run(fmt.Sprint(tc.seconds), func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamFails(fmt.Errorf("wrapped: %w",
				&service.ChatLimitError{Code: "rate_limited", RetryAfterSeconds: tc.seconds}))})
			w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
			if w.Code != http.StatusTooManyRequests || w.Header().Get("Retry-After") != tc.want {
				t.Fatalf("status=%d retry=%q, want 429/%q", w.Code, w.Header().Get("Retry-After"), tc.want)
			}
			var envelope struct {
				Code    int             `json:"code"`
				Data    json.RawMessage `json:"data"`
				Message string          `json:"message"`
			}
			if err := json.Unmarshal(w.Body.Bytes(), &envelope); err != nil {
				t.Fatal(err)
			}
			if envelope.Code != 429 || string(envelope.Data) != "null" ||
				envelope.Message != "chat request rejected by a usage limit (rate_limited)" {
				t.Fatalf("unexpected envelope: %s", w.Body.String())
			}
		})
	}
}

func TestChatHandler_Validation(t *testing.T) {
	cases := []struct {
		name string
		body string
	}{
		{"empty messages", `{}`},
		{"empty messages array", `{"messages":[]}`},
		{"invalid role", `{"messages":[{"role":"robot","content":"hi"}]}`},
		{"malformed json", `{"messages":`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{})
			w := performChatRequest(r, tc.body)
			if w.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400", w.Code)
			}
			var resp map[string]any
			if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
				t.Fatalf("response not JSON: %v", err)
			}
			if resp["code"] != float64(http.StatusBadRequest) {
				t.Errorf("code = %v, want 400", resp["code"])
			}
		})
	}
}

// TestChatHandler_ModelTooLong: a model id beyond ChatMaxModelLen is
// rejected with 400 before any upstream spend (the service is never called).
func TestChatHandler_ModelTooLong(t *testing.T) {
	called := false
	mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		called = true
		return nil, nil, errors.New("must not be called")
	}}
	r, _ := chatTestRouter(mock)
	body := `{"model":"` + strings.Repeat("m", model.ChatMaxModelLen+1) + `","messages":[{"role":"user","content":"hi"}]}`
	w := performChatRequest(r, body)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
	var resp map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("response not JSON: %v", err)
	}
	if resp["message"] != "model id too long" {
		t.Errorf("message = %v, want %q", resp["message"], "model id too long")
	}
	if called {
		t.Error("streamFn was called for an over-long model id")
	}
}

func TestChatHandler_SystemMessageBudget(t *testing.T) {
	bigSystem := strings.Repeat("a", 128<<10)
	sse := "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n"
	var got chatCall
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, &got)})
	body := `{"messages":[{"role":"system","content":"` + bigSystem + `"},{"role":"user","content":"hi"}]}`
	w := performChatRequest(r, body)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	if len(got.messages) != 2 || got.messages[0].Role != "system" {
		t.Errorf("messages relayed = %+v, want [system ..., user hi]", got.messages)
	}
}

func TestChatHandler_ToolsValidation(t *testing.T) {
	tooMany := strings.Builder{}
	tooMany.WriteString(`{"messages":[{"role":"user","content":"hi"}],"tools":[`)
	for i := 0; i < model.ChatMaxTools+1; i++ {
		if i > 0 {
			tooMany.WriteString(",")
		}
		tooMany.WriteString(`{"type":"function"}`)
	}
	tooMany.WriteString(`]}`)

	cases := []struct {
		name string
		body string
	}{
		{"too many tools", tooMany.String()},
		{"invalid tool element (non-object)", `{"messages":[{"role":"user","content":"hi"}],"tools":[null]}`},
		{"invalid tool element (empty)", `{"messages":[{"role":"user","content":"hi"}],"tools":[""]}`},
		{"invalid tool element (array)", `{"messages":[{"role":"user","content":"hi"}],"tools":[[]]}`},
		{"body too large", `{"messages":[{"role":"user","content":"hi"}],"padding":"` + strings.Repeat("a", chatMaxBodyBytes+1) + `"}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{})
			w := performChatRequest(r, tc.body)
			if w.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400", w.Code)
			}
		})
	}

	// 合法 tools + thinking 透传到 svc。
	t.Run("valid tools and thinking relayed", func(t *testing.T) {
		sse := "data: [DONE]\n\n"
		var got chatCall
		r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, &got)})
		w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","name":"ls"}],"thinking_enabled":true}`)
		if w.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", w.Code)
		}
		if len(got.tools) != 1 {
			t.Fatalf("tools = %d, want 1", len(got.tools))
		}
		if got.thinkingEnabled == nil || !*got.thinkingEnabled {
			t.Fatalf("thinking_enabled not relayed: %v", got.thinkingEnabled)
		}
	})
}

func TestChatHandler_ServiceErrors(t *testing.T) {
	cases := []struct {
		name   string
		err    error
		status int
	}{
		{"not enabled", service.ErrChatNotEnabled, http.StatusNotFound},
		{"no access", service.ErrChatNoAccess, http.StatusForbidden},
		{"upstream rate limited", service.ErrChatRateLimited, http.StatusTooManyRequests},
		{"upstream rejected", service.ErrChatUpstreamRejected, http.StatusBadGateway},
		{"upstream error", service.ErrChatUpstreamError, http.StatusBadGateway},
		{"internal", errors.New("boom"), http.StatusInternalServerError},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamFails(tc.err)})
			w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
			if w.Code != tc.status {
				t.Fatalf("status = %d, want %d", w.Code, tc.status)
			}
			var resp map[string]any
			if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
				t.Fatalf("response not JSON: %v", err)
			}
			if resp["code"] != float64(tc.status) {
				t.Errorf("code = %v, want %d", resp["code"], tc.status)
			}
			if resp["data"] != nil {
				t.Errorf("data = %v, want null", resp["data"])
			}
		})
	}
}

// TestChatHandler_UnknownModelMapped locks the two model-selection error
// mappings: an unknown catalog id is a client error (400), a known model the
// plan excludes is forbidden (403).
func TestChatHandler_UnknownModelMapped(t *testing.T) {
	cases := []struct {
		name   string
		err    error
		status int
	}{
		{"unknown model", service.ErrChatUnknownModel, http.StatusBadRequest},
		{"model not allowed", service.ErrChatModelNotAllowed, http.StatusForbidden},
		{"request shape not supported by the model", service.ErrChatRequestShape, http.StatusBadRequest},
		{"model lacks vision", service.ErrChatModelNoVision, http.StatusBadRequest},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamFails(tc.err)})
			w := performChatRequest(r, `{"model":"some-model","messages":[{"role":"user","content":"hi"}]}`)
			if w.Code != tc.status {
				t.Fatalf("status = %d, want %d", w.Code, tc.status)
			}
			var resp map[string]any
			if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
				t.Fatalf("response not JSON: %v", err)
			}
			if resp["message"] != tc.err.Error() {
				t.Errorf("message = %v, want %q", resp["message"], tc.err.Error())
			}
		})
	}
}

func TestChatHandler_StreamSuccess(t *testing.T) {
	// Upstream SSE with two chunks — the relay must emit both and flush.
	sse := "data: {\"choices\":[{\"delta\":{\"content\":\"你\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"好\"}}]}\n\ndata: [DONE]\n\n"
	var got chatCall
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, &got)})
	w := performChatRequest(r, `{"messages":[{"role":"system","content":"be brief"},{"role":"user","content":"hi"}]}`)

	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	if ct := w.Header().Get("Content-Type"); ct != "text/event-stream" {
		t.Errorf("content-type = %q, want text/event-stream", ct)
	}
	if body := w.Body.String(); body != sse {
		t.Errorf("relayed body = %q, want %q", body, sse)
	}
	if got.userID != "u-1" {
		t.Errorf("userID = %q, want u-1", got.userID)
	}
	if got.appID != "yunhou-website" {
		t.Errorf("appID = %q, want yunhou-website", got.appID)
	}
	if len(got.messages) != 2 || got.messages[1].Role != "user" || got.messages[1].Content != "hi" {
		t.Errorf("messages relayed = %+v, want [system be brief, user hi]", got.messages)
	}
}

// TestChatHandler_ModelFieldRelayed: the optional logical model id reaches
// the service verbatim; omitted (pre-multi-model clients) it arrives as "".
func TestChatHandler_ModelFieldRelayed(t *testing.T) {
	sse := "data: [DONE]\n\n"
	var got chatCall
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, &got)})
	w := performChatRequest(r, `{"model":"kimi-k3","messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	if got.logicalModel != "kimi-k3" {
		t.Errorf("logicalModel = %q, want kimi-k3", got.logicalModel)
	}

	got = chatCall{}
	w = performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (no model field)", w.Code)
	}
	if got.logicalModel != "" {
		t.Errorf("logicalModel = %q, want empty (server picks the default)", got.logicalModel)
	}
}

// TestChatHandler_RecordsUsageAfterStream: a completed stream meters exactly
// one usage event, with tokens parsed from the terminal usage chunk and the
// resolved route from the service.
func TestChatHandler_RecordsUsageAfterStream(t *testing.T) {
	sse := "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n" +
		"data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2,\"total_tokens\":9}}\n\n" +
		"data: [DONE]\n\n"
	mock := &mockChatStreamer{
		streamFn: func(ctx context.Context, userID, appID, logicalModel string, messages []model.ChatMessage, tools []json.RawMessage, thinkingEnabled *bool) (*http.Response, *service.ChatRoute, error) {
			return &http.Response{
				StatusCode: http.StatusOK,
				Body:       io.NopCloser(strings.NewReader(sse)),
				Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
			}, &service.ChatRoute{LogicalModel: "kimi-k3"}, nil
		},
	}
	r, _ := chatTestRouter(mock)
	w := performChatRequest(r, `{"model":"kimi-k3","messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	if len(mock.usageEvents) != 1 {
		t.Fatalf("usage events = %d, want 1", len(mock.usageEvents))
	}
	ev := mock.usageEvents[0]
	if ev.inputTokens != 7 || ev.outputTokens != 2 || ev.status != "ok" || ev.route.LogicalModel != "kimi-k3" {
		t.Errorf("usage event = %+v", ev)
	}
	if ev.userID != "u-1" || ev.appID != "yunhou-website" {
		t.Errorf("usage event identity = %s/%s, want u-1/yunhou-website", ev.userID, ev.appID)
	}
}

// TestChatHandler_NoUsageRecordedWhenUpstreamCallFails: no upstream response
// means no spend to meter.
func TestChatHandler_NoUsageRecordedWhenUpstreamCallFails(t *testing.T) {
	mock := &mockChatStreamer{
		streamFn: func(ctx context.Context, userID, appID, logicalModel string, messages []model.ChatMessage, tools []json.RawMessage, thinkingEnabled *bool) (*http.Response, *service.ChatRoute, error) {
			return nil, nil, service.ErrChatUpstreamError
		},
	}
	r, _ := chatTestRouter(mock)
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", w.Code)
	}
	if len(mock.usageEvents) != 0 {
		t.Errorf("usage events = %d, want 0 (no upstream spend happened)", len(mock.usageEvents))
	}
}

// failAfterWriter is an http.ResponseWriter whose body writes start failing
// once limit bytes have been written — a client that disconnected mid-stream.
type failAfterWriter struct {
	header  http.Header
	limit   int
	written int
}

func (w *failAfterWriter) Header() http.Header {
	if w.header == nil {
		w.header = http.Header{}
	}
	return w.header
}

func (w *failAfterWriter) WriteHeader(int) {}
func (w *failAfterWriter) Flush()          {}

func (w *failAfterWriter) Write(p []byte) (int, error) {
	if w.written >= w.limit {
		return 0, errors.New("client gone")
	}
	w.written += len(p)
	return len(p), nil
}

// scriptReader yields one chunk per Read — an upstream whose SSE events
// arrive in separate packets (so the relay writes them separately too).
type scriptReader struct {
	chunks []string
	idx    int
}

func (r *scriptReader) Read(p []byte) (int, error) {
	if r.idx >= len(r.chunks) {
		return 0, io.EOF
	}
	n := copy(p, r.chunks[r.idx])
	r.idx++
	return n, nil
}

// TestChatHandler_AnthropicAbnormalTerminationNoDone: an Anthropic-protocol
// upstream that ends without message_stop must NOT produce a [DONE] chunk —
// per the client contract a missing [DONE] means failure, and clients stop
// parsing at [DONE], so a synthetic one would render the partial answer as
// complete. Covers both endings: upstream read error (the handler's
// upstream-broke error event must come LAST, after the flushed usage chunk)
// and clean EOF. The reported tokens are metered in both cases.
func TestChatHandler_AnthropicAbnormalTerminationNoDone(t *testing.T) {
	anthropicEvents := "event: message_start\n" +
		"data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":42}}}\n\n" +
		"event: content_block_delta\n" +
		"data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"半\"}}\n\n" +
		"event: message_delta\n" +
		"data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}\n\n"

	t.Run("upstream error", func(t *testing.T) {
		mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
				Body:       llm.TranslateAnthropicStream(io.NopCloser(&errAfterReader{data: anthropicEvents})),
			}, &service.ChatRoute{LogicalModel: "kimi-k3", Protocol: llm.ProtocolAnthropic}, nil
		}}
		r, _ := chatTestRouter(mock)
		w := performChatRequest(r, `{"model":"kimi-k3","messages":[{"role":"user","content":"hi"}]}`)
		if w.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200 (stream had already started)", w.Code)
		}
		body := w.Body.String()
		if strings.Contains(body, "data: [DONE]") {
			t.Errorf("client stream must NOT contain [DONE] on abnormal termination:\n%s", body)
		}
		if !strings.Contains(body, `"prompt_tokens":42`) || !strings.Contains(body, `"completion_tokens":7`) {
			t.Errorf("flushed usage chunk missing from client stream:\n%s", body)
		}
		if !strings.HasSuffix(body, chatUpstreamBrokeEvent) {
			t.Errorf("client stream must END with the upstream-broke error event, got:\n%s", body)
		}
		if len(mock.usageEvents) != 1 {
			t.Fatalf("usage events = %d, want 1", len(mock.usageEvents))
		}
		ev := mock.usageEvents[0]
		if ev.inputTokens != 42 || ev.outputTokens != 7 || ev.status != "upstream_error" {
			t.Errorf("usage event = %+v, want 42/7 upstream_error", ev)
		}
	})

	t.Run("clean EOF without message_stop", func(t *testing.T) {
		mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
				Body:       llm.TranslateAnthropicStream(io.NopCloser(strings.NewReader(anthropicEvents))),
			}, &service.ChatRoute{LogicalModel: "kimi-k3", Protocol: llm.ProtocolAnthropic}, nil
		}}
		r, _ := chatTestRouter(mock)
		w := performChatRequest(r, `{"model":"kimi-k3","messages":[{"role":"user","content":"hi"}]}`)
		if w.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", w.Code)
		}
		body := w.Body.String()
		if strings.Contains(body, "data: [DONE]") {
			t.Errorf("client stream must NOT contain [DONE] when message_stop never arrived:\n%s", body)
		}
		if !strings.Contains(body, `"prompt_tokens":42`) {
			t.Errorf("flushed usage chunk missing from client stream:\n%s", body)
		}
		if len(mock.usageEvents) != 1 {
			t.Fatalf("usage events = %d, want 1", len(mock.usageEvents))
		}
		if ev := mock.usageEvents[0]; ev.inputTokens != 42 || ev.outputTokens != 7 {
			t.Errorf("usage event = %+v, want 42/7 (partial consumption metered)", ev)
		}
	})
}

// TestChatHandler_RecordsUsageOnClientDisconnect: the client disconnects
// mid-stream, right before the chunk carrying the terminal usage object —
// so the usage never reaches the client, but the tokens were spent upstream
// and must still be metered (status "disconnected").
func TestChatHandler_RecordsUsageOnClientDisconnect(t *testing.T) {
	chunk1 := "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
	usageChunk := "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2,\"total_tokens\":9}}\n\n"
	mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
			Body:       io.NopCloser(&scriptReader{chunks: []string{chunk1, usageChunk, "data: [DONE]\n\n"}}),
		}, &service.ChatRoute{LogicalModel: "deepseek-flash"}, nil
	}}
	h := NewChatHandler(mock, nil)
	w := &failAfterWriter{limit: len(chunk1)} // first chunk relays, then the client is gone
	c, _ := gin.CreateTestContext(w)
	c.Request = httptest.NewRequest(http.MethodPost, "/chat", strings.NewReader(`{"messages":[{"role":"user","content":"hi"}]}`))
	c.Request.Header.Set("Content-Type", "application/json")
	c.Set(middleware.ContextUserID, "u-1")
	c.Set(middleware.ContextAppID, "yunhou-website")
	h.StreamChat(c)

	if w.written != len(chunk1) {
		t.Errorf("client received %d bytes, want exactly the first chunk (%d)", w.written, len(chunk1))
	}
	if len(mock.usageEvents) != 1 {
		t.Fatalf("usage events = %d, want 1", len(mock.usageEvents))
	}
	ev := mock.usageEvents[0]
	if ev.status != "disconnected" {
		t.Errorf("status = %q, want disconnected", ev.status)
	}
	if ev.inputTokens != 7 || ev.outputTokens != 2 {
		t.Errorf("usage = %d/%d tokens, want 7/2 (spent tokens recorded despite disconnect)", ev.inputTokens, ev.outputTokens)
	}
}

func TestChatHandler_GetModels(t *testing.T) {
	mock := &mockChatStreamer{allowedModels: []service.ChatModelInfo{
		{ID: "deepseek-flash", DisplayName: "DeepSeek Flash", Provider: "deepseek", Default: true},
	}}
	r := chatModelsTestRouter(mock)
	req := httptest.NewRequest(http.MethodGet, "/chat/models", nil)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	body := w.Body.String()
	if !strings.Contains(body, `"code":0`) {
		t.Errorf("body missing code 0: %s", body)
	}
	if !strings.Contains(body, "deepseek-flash") {
		t.Errorf("body missing model id: %s", body)
	}
	if !strings.Contains(body, `"default":true`) {
		t.Errorf("body missing default flag: %s", body)
	}
}

func TestChatHandler_GetModelsNoAccess(t *testing.T) {
	mock := &mockChatStreamer{allowedErr: service.ErrChatNoAccess}
	r := chatModelsTestRouter(mock)
	req := httptest.NewRequest(http.MethodGet, "/chat/models", nil)
	w := httptest.NewRecorder()
	r.ServeHTTP(w, req)
	if w.Code != http.StatusForbidden {
		t.Fatalf("status = %d, want 403", w.Code)
	}
	var resp map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("response not JSON: %v", err)
	}
	if resp["message"] != service.ErrChatNoAccess.Error() {
		t.Errorf("message = %v, want %q", resp["message"], service.ErrChatNoAccess.Error())
	}
}

func TestChatHandler_AccessLog_Success(t *testing.T) {
	sse := "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"世界\"}}]}\n\ndata: [DONE]\n\n"
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	body := `{"session_id":"sess-abc-123","messages":[{"role":"user","content":"hi"}]}`
	w := performChatRequest(r, body)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}

	lines := strings.Split(strings.TrimSpace(logBuf.String()), "\n")
	if len(lines) != 1 {
		t.Fatalf("log lines = %d, want 1: %q", len(lines), logBuf.String())
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(lines[0]), &entry); err != nil {
		t.Fatalf("log line not JSON: %v (%s)", err, lines[0])
	}
	if entry.Status != "ok" {
		t.Errorf("status = %q, want ok", entry.Status)
	}
	if entry.UserID != "u-1" {
		t.Errorf("user_id = %q, want u-1", entry.UserID)
	}
	if entry.AppID != "yunhou-website" {
		t.Errorf("app_id = %q, want yunhou-website", entry.AppID)
	}
	if entry.SessionID != "sess-abc-123" {
		t.Errorf("session_id = %q, want sess-abc-123", entry.SessionID)
	}
	if len(entry.Input) != 1 || entry.Input[0].Content != "hi" {
		t.Errorf("input = %+v, want [user hi]", entry.Input)
	}
	if entry.Output != "你好世界" {
		t.Errorf("output = %q, want 你好世界 (parsed from SSE deltas)", entry.Output)
	}
	if entry.MessageCount != 1 || entry.InputBytes != 2 {
		t.Errorf("counts = %d/%d, want 1/2", entry.MessageCount, entry.InputBytes)
	}
	if entry.OutputBytes != len("你好世界") {
		t.Errorf("output_bytes = %d, want %d", entry.OutputBytes, len("你好世界"))
	}
	if entry.TS == "" {
		t.Error("ts is empty")
	}
}

// TestChatHandler_AccessLog_Model: the audit line records the RESOLVED model
// (what actually served the request), not the raw client value.
func TestChatHandler_AccessLog_Model(t *testing.T) {
	sse := "data: [DONE]\n\n"
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Model != "deepseek-flash" {
		t.Errorf("model = %q, want the resolved route model deepseek-flash", entry.Model)
	}
}

// TestChatHandler_AccessLog_ModelTruncated: an over-long model id is rejected
// with 400, but the raw value still reaches the audit line — it must be
// truncated there, not mirrored in full (the body cap would otherwise let one
// line carry ~300 KiB of junk).
func TestChatHandler_AccessLog_ModelTruncated(t *testing.T) {
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{})
	long := strings.Repeat("m", model.ChatMaxModelLen*4)
	w := performChatRequest(r, `{"model":"`+long+`","messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if want := model.ChatMaxModelLen + len("…"); len(entry.Model) != want {
		t.Errorf("logged model len = %d, want %d (cap + ellipsis)", len(entry.Model), want)
	}
	if !strings.HasSuffix(entry.Model, "…") {
		t.Errorf("logged model = %q, want an ellipsis marker", entry.Model)
	}
	if !utf8.ValidString(entry.Model) {
		t.Error("logged model is not valid UTF-8")
	}
}

func TestChatHandler_AccessLog_Error(t *testing.T) {
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFails(service.ErrChatNoAccess)})
	w := performChatRequest(r, `{"session_id":"sess-x","messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusForbidden {
		t.Fatalf("status = %d, want 403", w.Code)
	}
	lines := strings.Split(strings.TrimSpace(logBuf.String()), "\n")
	if len(lines) != 1 {
		t.Fatalf("log lines = %d, want 1: %q", len(lines), logBuf.String())
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(lines[0]), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "error" {
		t.Errorf("status = %q, want error", entry.Status)
	}
	if entry.Error != service.ErrChatNoAccess.Error() {
		t.Errorf("error = %q, want %q", entry.Error, service.ErrChatNoAccess.Error())
	}
	if entry.SessionID != "sess-x" {
		t.Errorf("session_id = %q, want sess-x", entry.SessionID)
	}
	if entry.Output != "" {
		t.Errorf("output = %q, want empty for failed request", entry.Output)
	}
}

// TestChatHandler_AccessLog_ErrorResolvedModel: a pre-stream failure AFTER
// model resolution records the resolved (effective) model on the error line
// — 旧客户端不带 model 时也能按模型归因排障（R7 follow-up，对齐成功路径
// 的 routeModel 语义）。
func TestChatHandler_AccessLog_ErrorResolvedModel(t *testing.T) {
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFailsWithRoute(service.ErrChatNoAccess, &service.ChatRoute{LogicalModel: "deepseek-flash"})})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusForbidden {
		t.Fatalf("status = %d, want 403", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "error" {
		t.Errorf("status = %q, want error", entry.Status)
	}
	if entry.Model != "deepseek-flash" {
		t.Errorf("model = %q, want the resolved route model deepseek-flash", entry.Model)
	}
}

// TestChatHandler_AccessLog_ErrorNilRouteKeepsRaw: when model resolution
// never happened (nil route — e.g. unknown model 400), the error line keeps
// the raw client value, unchanged from before.
func TestChatHandler_AccessLog_ErrorNilRouteKeepsRaw(t *testing.T) {
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFails(service.ErrChatUnknownModel)})
	w := performChatRequest(r, `{"model":"glm-typo","messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Model != "glm-typo" {
		t.Errorf("model = %q, want the raw client value glm-typo", entry.Model)
	}
}

// TestChatHandler_ChatNotReady503 locks the R7-N1/N2 mapping: a
// service-not-ready failure (catalog cold start / default model not
// published) degrades to 503 + Retry-After, never to a client error.
func TestChatHandler_ChatNotReady503(t *testing.T) {
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFails(service.ErrChatNotReady)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", w.Code)
	}
	if got := w.Header().Get("Retry-After"); got != "5" {
		t.Errorf("Retry-After = %q, want %q", got, "5")
	}
	var resp map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("response not JSON: %v", err)
	}
	if resp["code"] != float64(http.StatusServiceUnavailable) {
		t.Errorf("code = %v, want 503", resp["code"])
	}
	if resp["data"] != nil {
		t.Errorf("data = %v, want null", resp["data"])
	}
	if resp["message"] != service.ErrChatNotReady.Error() {
		t.Errorf("message = %v, want %q", resp["message"], service.ErrChatNotReady.Error())
	}
	lines := strings.Split(strings.TrimSpace(logBuf.String()), "\n")
	if len(lines) != 1 {
		t.Fatalf("log lines = %d, want 1: %q", len(lines), logBuf.String())
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(lines[0]), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "error" {
		t.Errorf("audit status = %q, want error", entry.Status)
	}
}

func TestExtractChatOutput(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{"standard stream", "data: {\"choices\":[{\"delta\":{\"content\":\"你\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"好\"}}]}\n\ndata: [DONE]\n\n", "你好"},
		{"empty delta skipped", "data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\ndata: {\"choices\":[{\"delta\":{}}]}\n\ndata: [DONE]\n\n", ""},
		{"non-standard event omitted", "event: error\ndata: boom\n\n", ""},
		{"empty input", "", ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := extractChatOutput([]byte(tc.raw)); got != tc.want {
				t.Errorf("extractChatOutput = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestTruncateChatOutput_UTF8Boundary(t *testing.T) {
	// A multi-byte char straddling the cap must not be split in half.
	// Build a string whose byte 64 KiB-1 is the middle of a 3-byte char.
	filler := strings.Repeat("a", chatOutputLogCap-1)
	s := filler + "你好"
	got, truncated := truncateChatOutput(s)
	if !truncated {
		t.Fatal("truncated = false, want true")
	}
	if !utf8.ValidString(got) {
		t.Fatalf("truncated output is not valid UTF-8: %q", got[len(got)-8:])
	}
	if len(got) > chatOutputLogCap {
		t.Errorf("len(got) = %d > cap %d", len(got), chatOutputLogCap)
	}
	// "你" occupies bytes 65535..65537 — the cut must land before it.
	if strings.HasSuffix(got, "你") || strings.Contains(got, "你") {
		t.Errorf("truncated output contains a split multi-byte char: %q", got[len(got)-8:])
	}
}

func TestChatHandler_AccessLog_TruncatedOutput(t *testing.T) {
	// A reply longer than the log cap: the line must carry the cap-sized
	// (rune-safe) output, the truncated flag, and the REAL output_bytes.
	big := strings.Repeat("答", chatOutputLogCap/2+100) // > cap in bytes
	sse := "data: {\"choices\":[{\"delta\":{\"content\":\"" + big + "\"}}]}\n\ndata: [DONE]\n\n"
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	if w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`); w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if !entry.OutputTruncated {
		t.Error("output_truncated = false, want true")
	}
	if len(entry.Output) > chatOutputLogCap {
		t.Errorf("logged output len = %d > cap %d", len(entry.Output), chatOutputLogCap)
	}
	if !utf8.ValidString(entry.Output) {
		t.Error("logged output is not valid UTF-8")
	}
	if want := len(big); entry.OutputBytes != want {
		t.Errorf("output_bytes = %d, want real length %d", entry.OutputBytes, want)
	}
}

func TestChatHandler_AccessLog_InvalidBody(t *testing.T) {
	// JSON binding failures must also leave an audit line (status=error).
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{})
	w := performChatRequest(r, `{"messages":`)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "error" || entry.Error != "invalid request body" {
		t.Errorf("status/error = %q/%q, want error/invalid request body", entry.Status, entry.Error)
	}
}

func TestChatHandler_AccessLog_UpstreamBroke(t *testing.T) {
	// An upstream that dies mid-stream must be audited as upstream_error
	// (not "disconnected" — that means the CLIENT went away).
	mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
			Body:       io.NopCloser(&errAfterReader{data: "data: {\"choices\":[{\"delta\":{\"content\":\"半\"}}]}\n\n"}),
		}, &service.ChatRoute{LogicalModel: "deepseek-flash"}, nil
	}}
	r, logBuf := chatTestRouterWithLog(mock)
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (stream had already started)", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "upstream_error" {
		t.Errorf("status = %q, want upstream_error", entry.Status)
	}
	if entry.Error == "" {
		t.Error("error message is empty for upstream_error")
	}
	if entry.Output != "半" {
		t.Errorf("output = %q, want the partial answer 半", entry.Output)
	}
}

// TestChatHandler_UpstreamBrokeInjectsErrorEvent: when the upstream stream
// breaks mid-answer, the client must receive an explicit in-stream error
// event after the partial chunks — not a [DONE]-less clean EOF that kaya
// would render as a completed answer.
func TestChatHandler_UpstreamBrokeInjectsErrorEvent(t *testing.T) {
	partial := "data: {\"choices\":[{\"delta\":{\"content\":\"半\"}}]}\n\n"
	mock := &mockChatStreamer{streamFn: func(context.Context, string, string, string, []model.ChatMessage, []json.RawMessage, *bool) (*http.Response, *service.ChatRoute, error) {
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
			Body:       io.NopCloser(&errAfterReader{data: partial}),
		}, &service.ChatRoute{LogicalModel: "deepseek-flash"}, nil
	}}
	r, _ := chatTestRouter(mock)
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (stream had already started)", w.Code)
	}
	want := partial + "\n\ndata: {\"error\":{\"message\":\"upstream stream interrupted\"}}\n\n"
	if body := w.Body.String(); body != want {
		t.Errorf("body = %q, want partial chunk + error event %q", body, want)
	}
}

func TestChatHandler_AccessLog_ErrorInputTruncated(t *testing.T) {
	// Validation-failed requests carry unvalidated content — the audit line
	// must cap it (per message) instead of mirroring the full payload.
	long := strings.Repeat("滥", chatInputLogCap)
	body := `{"messages":[{"role":"invalid","content":"` + long + `"}]}`
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{})
	w := performChatRequest(r, body)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if entry.Status != "error" {
		t.Errorf("status = %q, want error", entry.Status)
	}
	if !entry.InputTruncated {
		t.Error("input_truncated = false, want true")
	}
	if len(entry.Input) != 1 || len(entry.Input[0].Content) > chatInputLogCap {
		t.Errorf("logged input content len = %d, want <= %d", len(entry.Input[0].Content), chatInputLogCap)
	}
	if !utf8.ValidString(entry.Input[0].Content) {
		t.Error("logged input is not valid UTF-8")
	}
	// input_bytes still reflects the REAL (rejected) payload size.
	if entry.InputBytes != len(long) {
		t.Errorf("input_bytes = %d, want real length %d", entry.InputBytes, len(long))
	}
}

// TestChatHandler_AccessLog_ReasoningContentCapped: thinking traces are
// model-internal text bounded only by the request body cap, so mirroring
// them in full would balloon the audit log. The logged input must carry a
// capped (rune-safe) sample with input_truncated set, while input_bytes
// still counts the REAL reasoning bytes — reasoning is billed upstream
// input on continuations, so the cost metric must not ignore it.
func TestChatHandler_AccessLog_ReasoningContentCapped(t *testing.T) {
	const wantCap = 1 << 10
	big := strings.Repeat("推", wantCap) // 3x the cap in bytes
	sse := "data: [DONE]\n\n"
	r, logBuf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	body := `{"messages":[{"role":"assistant","content":"好的","reasoning_content":"` + big + `"}]}`
	if w := performChatRequest(r, body); w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	var entry chatAccessEntry
	if err := json.Unmarshal([]byte(strings.TrimSpace(logBuf.String())), &entry); err != nil {
		t.Fatalf("log line not JSON: %v", err)
	}
	if len(entry.Input) != 1 {
		t.Fatalf("logged input len = %d, want 1", len(entry.Input))
	}
	if got := len(entry.Input[0].ReasoningContent); got > wantCap {
		t.Errorf("logged reasoning len = %d, want <= %d", got, wantCap)
	}
	if !entry.InputTruncated {
		t.Error("input_truncated = false, want true (reasoning was capped)")
	}
	if !utf8.ValidString(entry.Input[0].ReasoningContent) {
		t.Error("logged reasoning is not valid UTF-8 (rune boundary broken)")
	}
	if want := len("好的") + len(big); entry.InputBytes != want {
		t.Errorf("input_bytes = %d, want real content+reasoning length %d", entry.InputBytes, want)
	}
}

// TestChatHandler_ToolMessagesAcceptance locks the structured tool_call
// relay: role=tool messages and assistant turns carrying tool_calls must
// pass validation (including empty content, which the OpenAI convention
// allows there) and reach the service verbatim with their tool_calls /
// tool_call_id fields intact. This is the proxy half of eliminating the text
// "[tool call: ...]" annotation that broke the built-in model's tool calling.
func TestChatHandler_ToolMessagesAcceptance(t *testing.T) {
	sse := "data: [DONE]\n\n"
	var got chatCall
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, &got)})
	// A multi-turn tool loop: assistant (empty content + tool_calls) followed
	// by a tool result (role=tool + tool_call_id).
	body := `{"messages":[` +
		`{"role":"user","content":"list files"},` +
		`{"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"run_shell","arguments":"{\"cmd\":\"ls\"}"}}]},` +
		`{"role":"tool","content":"file_a\nfile_b","tool_call_id":"call_1"}` +
		`]}`
	w := performChatRequest(r, body)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (tool messages must be accepted)", w.Code)
	}
	if len(got.messages) != 3 {
		t.Fatalf("relayed messages = %d, want 3", len(got.messages))
	}
	assistant := got.messages[1]
	if assistant.Role != "assistant" || len(assistant.ToolCalls) != 1 {
		t.Fatalf("assistant tool_calls not relayed: %+v", assistant)
	}
	tc := assistant.ToolCalls[0]
	if tc.ID != "call_1" || tc.Type != "function" || tc.Function.Name != "run_shell" {
		t.Errorf("tool_call shape wrong: %+v", tc)
	}
	if tc.Function.Arguments != `{"cmd":"ls"}` {
		t.Errorf("arguments = %q, want JSON string {\"cmd\":\"ls\"}", tc.Function.Arguments)
	}
	tool := got.messages[2]
	if tool.Role != "tool" || tool.ToolCallID != "call_1" || tool.Content != "file_a\nfile_b" {
		t.Errorf("tool result not relayed with tool_call_id: %+v", tool)
	}
}

// TestChatHandler_ToolRoleEmptyContentAccepted: role=tool with empty content
// is legitimate (a tool that ran but produced no stdout) and must not trip the
// "message content is required" check.
func TestChatHandler_ToolRoleEmptyContentAccepted(t *testing.T) {
	sse := "data: [DONE]\n\n"
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	body := `{"messages":[{"role":"user","content":"hi"},` +
		`{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"noop","arguments":"{}"}}]},` +
		`{"role":"tool","content":"","tool_call_id":"c1"}]}`
	w := performChatRequest(r, body)
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (empty tool content must be accepted)", w.Code)
	}
}

// TestChatHandler_UpstreamRejectedDetail: a structured upstream rejection is
// surfaced to the client as 502 with the fixed message (backwards compatible)
// PLUS data.upstream_status/upstream_code/upstream_message, and the audit
// line records upstream_status/upstream_code.
func TestChatHandler_UpstreamRejectedDetail(t *testing.T) {
	rej := &service.ChatUpstreamRejection{
		Status:  http.StatusBadRequest,
		Code:    service.UpstreamCodeContextLengthExceeded,
		Message: "maximum context length is 65536",
	}
	r, buf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFails(rej)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", w.Code)
	}
	var resp map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("response not JSON: %v", err)
	}
	if resp["message"] != service.ErrChatUpstreamRejected.Error() {
		t.Errorf("message = %v, want %q", resp["message"], service.ErrChatUpstreamRejected.Error())
	}
	data, ok := resp["data"].(map[string]any)
	if !ok {
		t.Fatalf("data = %v, want object", resp["data"])
	}
	if data["upstream_status"] != float64(400) {
		t.Errorf("upstream_status = %v, want 400", data["upstream_status"])
	}
	if data["upstream_code"] != service.UpstreamCodeContextLengthExceeded {
		t.Errorf("upstream_code = %v, want %q", data["upstream_code"], service.UpstreamCodeContextLengthExceeded)
	}
	if data["upstream_message"] != rej.Message {
		t.Errorf("upstream_message = %v, want %q", data["upstream_message"], rej.Message)
	}

	line := strings.TrimSpace(buf.String())
	if line == "" {
		t.Fatal("audit log empty")
	}
	var entry map[string]any
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		t.Fatalf("audit line not JSON: %v", err)
	}
	if entry["upstream_status"] != float64(400) {
		t.Errorf("audit upstream_status = %v, want 400", entry["upstream_status"])
	}
	if entry["upstream_code"] != service.UpstreamCodeContextLengthExceeded {
		t.Errorf("audit upstream_code = %v, want %q", entry["upstream_code"], service.UpstreamCodeContextLengthExceeded)
	}
}

// TestChatHandler_PlainErrorsKeepNullData: error mappings without structured
// upstream detail (bare sentinel, other error classes) keep data == null, so
// older clients see no shape change — and the audit line omits the upstream
// fields entirely (omitempty protects log consumers).
func TestChatHandler_PlainErrorsKeepNullData(t *testing.T) {
	r, buf := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamFails(service.ErrChatUpstreamRejected)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", w.Code)
	}
	var resp map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("response not JSON: %v", err)
	}
	if resp["data"] != nil {
		t.Errorf("data = %v, want null for bare sentinel", resp["data"])
	}

	line := strings.TrimSpace(buf.String())
	if line == "" {
		t.Fatal("audit log empty")
	}
	var entry map[string]any
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		t.Fatalf("audit line not JSON: %v", err)
	}
	if _, ok := entry["upstream_status"]; ok {
		t.Errorf("audit upstream_status present on plain error: %v", entry["upstream_status"])
	}
	if _, ok := entry["upstream_code"]; ok {
		t.Errorf("audit upstream_code present on plain error: %v", entry["upstream_code"])
	}
}

// T6：/chat 保留既有 envelope（{code,data,message}）；本地限制拒绝
// （业务速率 / 并发 / 额度 / 余额）必须是 429 + 准确的业务说明 —— 不得
// 降级成 generic 502，也不得把一个从未出站的请求说成"上游错误"。
func TestChatHandler_LocalLimitEnvelope(t *testing.T) {
	for _, tc := range []struct{ name, code string }{
		{"rate_limited", "rate_limited"},
		{"insufficient_capacity", "insufficient_capacity"},
		{"quota_exceeded", "quota_exceeded"},
		{"insufficient_balance", "insufficient_balance"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r, _ := chatTestRouter(&mockChatStreamer{
				streamFn: streamFails(&service.ChatLimitError{Code: tc.code}),
			})
			w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
			if w.Code != http.StatusTooManyRequests {
				t.Fatalf("status = %d, want 429", w.Code)
			}
			var resp map[string]any
			if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
				t.Fatalf("response not JSON: %v", err)
			}
			if resp["code"] != float64(http.StatusTooManyRequests) {
				t.Errorf("code = %v, want 429", resp["code"])
			}
			if resp["data"] != nil {
				t.Errorf("data = %v, want null (既有 envelope 形状不变)", resp["data"])
			}
			msg, _ := resp["message"].(string)
			if !strings.Contains(msg, tc.code) {
				t.Errorf("message = %q, want it to name %q", msg, tc.code)
			}
			if strings.Contains(msg, "upstream") {
				t.Errorf("message = %q, want no upstream wording for a local limit", msg)
			}
		})
	}
}

func TestChatCodexLargeContext(t *testing.T) {
	messages := []any{map[string]string{"role": "system", "content": strings.Repeat("p", 96<<10)}}
	for range 32 {
		messages = append(messages, map[string]string{"role": "user", "content": strings.Repeat("x", 320<<10)})
	}
	tools := make([]map[string]any, 32)
	for i := range tools {
		tools[i] = map[string]any{"type": "function", "function": map[string]string{"name": fmt.Sprintf("f%d", i), "description": strings.Repeat("a", 4096)}}
	}
	data, _ := json.Marshal(map[string]any{"messages": messages, "tools": tools, "stream": true})
	var got chatCall
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply("data: [DONE]\n\n", &got)})
	w := performChatRequest(r, string(data))
	if w.Code != 200 || len(got.messages) != 33 || len(got.tools) != 32 || got.logicalModel != "" || w.Body.String() != "data: [DONE]\n\n" {
		t.Fatalf("large context %d %s", w.Code, w.Body)
	}
}

func TestChatImageRedactionAllFields(t *testing.T) {
	uri := pngDataURI(t)
	var got chatCall
	r, logs := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply("data: {\"choices\":[{\"delta\":{\"content\":\""+uri+"\"}}]}\n\ndata: [DONE]\n\n", &got)})
	body := strings.ReplaceAll(`{"session_id":"IMG","messages":[{"role":"assistant","content":null,"name":"IMG","reasoning_content":"IMG","refusal":"IMG","tool_calls":[{"id":"1","type":"function","function":{"arguments":"IMG","name":"tool"}}]},{"role":"tool","tool_call_id":"1","content":[{"type":"image_url","image_url":{"url":"IMG"}}]}]}`, "IMG", uri)
	w := performChatRequest(r, body)
	if w.Code != 200 || !got.messages[1].HasImages() || !got.messages[0].ContentNull || !strings.Contains(w.Body.String(), uri) {
		t.Fatalf("wire: %d %s", w.Code, w.Body)
	}
	if strings.Contains(logs.String(), "iVBOR") || !strings.Contains(logs.String(), "[image omitted]") {
		t.Fatalf("audit: %s", logs)
	}
}

func TestChatSSEMissingDone(t *testing.T) {
	r, _ := chatTestRouter(&mockChatStreamer{streamFn: streamReply("data: {}\n\n", nil)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":""}]}`)
	if !strings.HasSuffix(w.Body.String(), chatUpstreamBrokeEvent) {
		t.Fatalf("silent EOF: %s", w.Body)
	}
}

func TestChatUsageOptOutStillMeters(t *testing.T) {
	const sse = "data: {\"choices\":[{\"delta\":{\"content\":\"hey\"}}]}\n\ndata: {\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2},\"choices\":[]}\n\ndata: [DONE]\n\n"
	r, m := chatTestRouter(&mockChatStreamer{streamFn: streamReply(sse, nil)})
	w := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}],"stream_options":{"include_usage":false}}`)
	if w.Code != 200 || strings.Contains(w.Body.String(), "usage") || !strings.Contains(w.Body.String(), "hey") || !strings.Contains(w.Body.String(), "[DONE]") || len(m.usageEvents) != 1 || m.usageEvents[0].inputTokens != 7 {
		t.Fatal(w.Code, w.Body, m.usageEvents)
	}
}
func TestChatMissingCompletionUsage(t *testing.T) {
	r, m := chatTestRouter(&mockChatStreamer{streamFn: streamReply(`{"id":"kept","object":"chat.completion","choices":[{"message":{"role":"assistant","content":"hello"}}]}`, nil)})
	w := performChatRequest(r, `{"stream":false,"messages":[{"role":"user","content":"hi"}]}`)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"id":"kept"`) || !strings.Contains(w.Body.String(), `"estimated":true`) || len(m.usageEvents) != 1 || m.usageEvents[0].outputTokens != 2 {
		t.Fatal(w.Code, w.Body, m.usageEvents)
	}
}

func TestChatRedactEscapedAndSplitImage(t *testing.T) {
	const upstream = "data: {\"choices\":[{\"delta\":{\"content\":\"data:im\"}}]}\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"age/png;base64,secret\"}}]}\r\n\r\ndata: [DONE]\r\n\r\n"
	r, audit := chatTestRouterWithLog(&mockChatStreamer{streamFn: streamReply(upstream, nil)})
	w := performChatRequest(r, `{"messages":[{"role":"assistant","content":"data:image\\/png;base64,secret","tool_calls":[{"id":"i","type":"function","function":{"name":"f","arguments":"data:image\\/png;base64,secret"}}]}]}`)
	if w.Code != 200 || w.Body.String() != upstream || strings.Contains(audit.String(), "secret") || !strings.Contains(audit.String(), "[image omitted]") {
		t.Fatal(w.Code, w.Body, audit)
	}
}

func TestChatForbiddenReasons(t *testing.T) {
	for _, tc := range []struct {
		err     error
		reason  string
		message string
	}{
		{service.ErrChatNoAccess, "subscription_required", service.ErrChatNoAccess.Error()},
		{service.ErrChatSubscriptionExpired, "subscription_expired", service.ErrChatNoAccess.Error()},
		{service.ErrChatEntitlementNotReady, "entitlement_not_ready", service.ErrChatNoAccess.Error()},
		{service.ErrChatModelNotAllowed, "model_not_allowed", service.ErrChatModelNotAllowed.Error()},
	} {
		t.Run(tc.reason, func(t *testing.T) {
			mock := &mockChatStreamer{streamFn: streamFails(tc.err), allowedErr: tc.err}
			r, _ := chatTestRouter(mock)
			post := performChatRequest(r, `{"messages":[{"role":"user","content":"hi"}]}`)
			get := httptest.NewRecorder()
			chatModelsTestRouter(mock).ServeHTTP(get, httptest.NewRequest("GET", "/chat/models", nil))
			for _, w := range []*httptest.ResponseRecorder{post, get} {
				var resp map[string]any
				if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
					t.Fatal(err)
				}
				data, exists := resp["data"]
				if w.Code != 403 || resp["code"] != float64(403) || resp["reason"] != tc.reason || resp["message"] != tc.message || !exists || data != nil {
					t.Errorf("unexpected response %d %s", w.Code, w.Body.String())
				}
			}
		})
	}
}
