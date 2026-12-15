// openai_chat.go — OpenAI Chat Completions 协议适配器（Task 8）。
//
// Adapted from the candidate branch internal/llm/openai.go
// (BuildOpenAIPayload + UsageTracker, 基线报告 §3.2). Kept and extended:
//   - stream_options.include_usage is ALWAYS set on streaming calls (设计
//     §7.1: 适配器必须显式请求流式 usage；上游确实不提供才进入 estimated/
//     unknown 路径 — 适配器不请求而把可获得的用量记为未知是被禁止的).
//   - The forced output cap is forwarded as max_tokens (设计 §7.2: 不允许
//     无限输出).
//   - usage parsing keeps nil-vs-zero fidelity and full bucket detail
//     (cached/reasoning), instead of the candidate's int-pair semantics.

package providers

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/yunhou/users/internal/inference/accounting"
	"github.com/yunhou/users/internal/inference/domain"
)

// OpenAIChat is the adapter for openai_chat deployments (OpenAI,
// DeepSeek, Moonshot, GLM, MiniMax and other OpenAI-compatible endpoints).
type OpenAIChat struct{}

var errChatRefusal = errors.New("providers: chat refusal cannot be translated faithfully")

// NewOpenAIChat builds the adapter.
func NewOpenAIChat() *OpenAIChat { return &OpenAIChat{} }

// Protocol implements Adapter.
func (a *OpenAIChat) Protocol() domain.Protocol { return domain.ProtocolOpenAIChat }

// Capabilities implements Adapter. include_usage is always requested, so
// streaming usage is available whenever the upstream honors it.
//
// Images: the chat-completions protocol carries image parts natively
// (image_url content parts) — the adapter relays them.
// ReasoningEfforts: the chat-completions protocol has the reasoning_effort
// knob, so every level of the vocabulary can be expressed verbatim.
func (a *OpenAIChat) Capabilities() domain.AdapterCapabilities {
	return domain.AdapterCapabilities{
		StreamingUsage: true, Tools: true, Reasoning: true, Images: true,
		ReasoningEfforts: domain.SupportedReasoningEfforts(),
	}
}

// Inclusion implements Adapter: OpenAI's prompt_tokens already contains
// cached_tokens, and completion_tokens already contains reasoning_tokens —
// accounting subtracts/folds accordingly so nothing is double-charged
// (设计 §7.1).
func (a *OpenAIChat) Inclusion() accounting.Inclusion {
	return accounting.Inclusion{ReasoningInOutput: true, CacheReadInInput: true}
}

// passthroughKeys are the sampling parameters this adapter relays verbatim.
var passthroughKeys = []string{"temperature", "top_p", "stop", "presence_penalty", "frequency_penalty", "seed", "parallel_tool_calls"}

// BuildPayload implements Adapter. Adapted from the candidate's
// BuildOpenAIPayload: same payload keys, plus the forced max_tokens cap,
// tool_choice and the passthrough allowlist. Passthrough keys OUTSIDE the
// allowlist are rejected explicitly — never silently dropped (设计: 不能静默
// 丢字段; e.g. Anthropic's top_k has no chat-completions equivalent).
func (a *OpenAIChat) BuildPayload(call *Call) ([]byte, error) {
	r := call.Request
	upstream := call.Deployment.UpstreamModel
	kaya := call.ClientProtocol == domain.ProtocolKayaChat
	id := strings.ToLower(upstream)
	deepseek := kaya && (strings.Contains(id, "deepseek") || strings.Contains(strings.ToLower(call.Deployment.BaseURL), "deepseek.com"))
	kimi := kaya && (strings.HasPrefix(id, "kimi-") || strings.HasPrefix(id, "moonshot-"))
	openai := kaya && (strings.HasPrefix(id, "gpt-") || strings.HasPrefix(id, "o1") || strings.HasPrefix(id, "o3") || strings.HasPrefix(id, "o4"))
	msgs := make([]any, 0, len(r.Messages)+1)
	payload := map[string]any{"model": upstream, "stream": r.Stream}
	if len(r.ResponseFormat) > 0 {
		format, schema, err := responseFormat(r.ResponseFormat)
		if err != nil {
			return nil, err
		}
		if (deepseek || kimi) && format == "json_schema" {
			// JSON mode needs an explicit JSON instruction. Keep the schema
			// in the prompt so the downgrade preserves the requested shape.
			payload["response_format"] = map[string]string{"type": "json_object"}
			msgs = append(msgs, map[string]any{"role": "system", "content": schemaPrompt(schema)})
		} else {
			payload["response_format"] = r.ResponseFormat
		}
	}
	for _, m := range r.Messages {
		if kaya && !openai && m.Role == "developer" {
			m.Role = "system"
		}
		if kaya && !openai && !m.HasImages() && (m.Role == "system" || m.Role == "assistant" || deepseek) {
			m.ContentParts = nil
		}
		if m.ContentParts == nil && !m.ContentNull {
			msgs = append(msgs, m)
			continue
		}
		w := map[string]any{"role": m.Role, "content": m.OpenAIWireContent()}
		if m.Name != "" {
			w["name"] = m.Name
		}
		if m.Refusal != nil {
			w["refusal"] = m.Refusal
		}
		if len(m.ToolCalls) > 0 {
			w["tool_calls"] = m.ToolCalls
		}
		if m.ToolCallID != "" {
			w["tool_call_id"] = m.ToolCallID
		}
		if m.ReasoningContent != "" {
			w["reasoning_content"] = m.ReasoningContent
		}
		msgs = append(msgs, w)
	}
	payload["messages"] = msgs
	if call.OutputCap > 0 {
		key := "max_tokens"
		if openai || (r.UseCompletionTokens && !deepseek && !kimi) {
			key = "max_completion_tokens"
		}
		payload[key] = call.OutputCap
	}
	if r.Stream {
		opts := map[string]any{"include_usage": true}
		for k, v := range r.StreamOptions {
			if k != "include_usage" {
				opts[k] = v
			}
		}
		payload["stream_options"] = opts
	}
	if len(r.Tools) > 0 {
		payload["tools"] = r.Tools
	}
	if len(r.ToolChoice) > 0 {
		payload["tool_choice"] = r.ToolChoice
	}
	// T8: 显式推理档位逐字透传（协议原生字段 reasoning_effort）。
	// 档位与开关的关系：档位是**更具体**的请求，档位在场时只发档位
	// （两个方言的旋钮同时发给一个上游不是协议忠实）；开关单独在场时
	// 仍发 thinking（DeepSeek 风格）。
	if (deepseek || kimi) && r.ReasoningEffort != "" {
		payload["thinking"] = map[string]string{"type": "enabled"}
	} else if r.ReasoningEffort != "" {
		payload["reasoning_effort"] = r.ReasoningEffort
	} else if openai && r.ThinkingEnabled != nil {
		effort := "none"
		if *r.ThinkingEnabled {
			effort = "medium"
		}
		payload["reasoning_effort"] = effort
	} else if r.ThinkingEnabled != nil {
		kind := "disabled"
		if *r.ThinkingEnabled {
			kind = "enabled"
		}
		payload["thinking"] = map[string]any{"type": kind}
	}
	for _, k := range passthroughKeys {
		if v, ok := r.Passthrough[k]; ok {
			payload[k] = v
		}
	}
	for k := range r.Passthrough {
		known := false
		for _, allowed := range passthroughKeys {
			if k == allowed {
				known = true
				break
			}
		}
		if !known {
			return nil, domain.NewError(domain.CodeInvalidInput,
				"providers: parameter "+k+" is not supported by the openai_chat protocol")
		}
	}
	return json.Marshal(payload)
}

// AuthHeaders implements Adapter.
func (a *OpenAIChat) AuthHeaders(auth Auth) (map[string]string, error) {
	switch auth.Type {
	case "", AuthTypeAPIKey, AuthTypeService, AuthTypeOAuth:
	default:
		return nil, domain.NewError(domain.CodeInvalidInput,
			"providers: openai_chat does not support auth type "+auth.Type)
	}
	if auth.Token == "" {
		return nil, nil
	}
	// OpenAI 兼容协议只认 bearer：静态 api_key/service 密钥与 OAuth 的
	// access token 都走 Authorization: Bearer。
	return map[string]string{"Authorization": "Bearer " + auth.Token}, nil
}

// WrapStream implements Adapter: the upstream already speaks OpenAI SSE, so
// the body passes through untouched; the incremental tracker meters it.
func (a *OpenAIChat) WrapStream(body io.ReadCloser) *Stream {
	return &Stream{Body: body, Tap: &OpenAIUsageTracker{}}
}

// openAINonStream is the non-streaming chat.completion shape we read usage
// from. The payload is relayed to the client untouched — this struct is a
// metering view only. Choices carry the visible content so a missing usage
// object can still be ESTIMATED from what was actually served (never 0).
type openAINonStream struct {
	ID      string       `json:"id"`
	Usage   *openAIUsage `json:"usage"`
	Choices []struct {
		Message struct {
			Content          string  `json:"content"`
			ReasoningContent string  `json:"reasoning_content"`
			Refusal          *string `json:"refusal"`
			ToolCalls        []struct {
				Function struct {
					Arguments string `json:"arguments"`
				} `json:"function"`
			} `json:"tool_calls"`
		} `json:"message"`
	} `json:"choices"`
}

// DecodeNonStream implements Adapter.
func (a *OpenAIChat) DecodeNonStream(body []byte) (*NonStreamResult, error) {
	var resp openAINonStream
	if err := json.Unmarshal(body, &resp); err != nil {
		return nil, fmt.Errorf("providers: decode openai chat.completion: %w", err)
	}
	out := &NonStreamResult{Payload: body, UpstreamRequestID: resp.ID}
	for _, ch := range resp.Choices {
		out.ContentBytes += int64(len(ch.Message.Content) + len(ch.Message.ReasoningContent))
		if ch.Message.Refusal != nil {
			out.hasRefusal = true
			out.ContentBytes += int64(len(*ch.Message.Refusal))
		}
		for _, call := range ch.Message.ToolCalls {
			out.ContentBytes += int64(len(call.Function.Arguments))
		}
	}
	if resp.Usage == nil {
		// The upstream genuinely did not report usage on a non-streaming
		// call — the estimated path handles it (设计 §7.1).
		return out, nil
	}
	out.UsageReported = true
	out.UsageRaw = rawUsageFromPayload(body, resp.Usage)
	out.Usage = domain.UsageBuckets{
		InputTokens:  resp.Usage.PromptTokens,
		OutputTokens: resp.Usage.CompletionTokens,
	}
	if resp.Usage.PromptDetails != nil {
		out.Usage.CacheReadTokens = resp.Usage.PromptDetails.CachedTokens
	}
	if resp.Usage.CompletionDetails != nil {
		out.Usage.ReasoningTokens = resp.Usage.CompletionDetails.ReasoningTokens
	}
	// 评审轮1 M5：cache_creation_input_tokens 计入 CacheWriteTokens（与流
	// 式 tap 及 Raw 留存口径一致，不丢弃缓存创建量）。
	out.Usage.CacheWriteTokens = resp.Usage.CacheCreationTokens
	return out, nil
}

// rawUsageFromPayload wraps the usage sub-object of a full payload into the
// schema-versioned raw_usage document (prompts/completions are never
// retained, 设计 §7.1).
func rawUsageFromPayload(full []byte, usage *openAIUsage) json.RawMessage {
	raw, err := json.Marshal(struct {
		SchemaVersion int          `json:"schema_version"`
		Usage         *openAIUsage `json:"usage"`
	}{SchemaVersion: 1, Usage: usage})
	if err != nil {
		return json.RawMessage(`{"schema_version":1}`)
	}
	return raw
}

// responseFormat parses just the discriminator and schema for adapters
// without native Structured Outputs. Native Chat preserves the entire object.
func responseFormat(raw json.RawMessage) (string, json.RawMessage, error) {
	var format struct {
		Type       string `json:"type"`
		JSONSchema struct {
			Schema json.RawMessage `json:"schema"`
		} `json:"json_schema"`
	}
	if err := json.Unmarshal(raw, &format); err == nil {
		switch format.Type {
		case "text", "json_object":
			return format.Type, nil, nil
		case "json_schema":
			schema := format.JSONSchema.Schema
			if len(schema) > 0 && schema[0] == '{' {
				return format.Type, schema, nil
			}
		}
	}
	return "", nil, domain.NewError(domain.CodeInvalidInput, "invalid response_format")
}

func schemaPrompt(schema json.RawMessage) string {
	return "Return only a JSON object matching the following JSON Schema, with no Markdown or explanation:\n" + string(schema)
}
