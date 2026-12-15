package model

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
)

// ContentPart is one element of a multimodal message content array (OpenAI
// shape). Only "text" and "image_url" are accepted at unmarshal time —
// anything else is a client error surfaced as 400, never silently dropped.
type ContentPart struct {
	Type     string    `json:"type"`
	Text     string    `json:"text,omitempty"`
	ImageURL *ImageURL `json:"image_url,omitempty"`
}

// ImageURL carries one image reference: an http(s) URL the upstream fetches
// itself (this server never fetches it — no SSRF surface), or an inline
// data:image/...;base64 URI.
type ImageURL struct {
	URL string `json:"url"`
	// Detail 是 OpenAI 视觉分档参数("low"/"high"/"auto"),透传上游;
	// Anthropic 无此概念,转换时忽略。透传是有意为之的规格决定(向前兼
	// 容):不设取值白名单,上游未来新增 detail 值无需服务端变更即可生效;
	// 非法值由上游 400 拒绝,客户端收到 502 固定文案,不会重试成功。
	Detail string `json:"detail,omitempty"`
}

// ChatMessage is one turn of a chat conversation, in the OpenAI-compatible
// shape that the DeepSeek chat.completions API consumes. The server proxies
// these verbatim upstream — kaya owns conversation history and sends the
// full context each request (stateless proxy, no server-side sessions).
type ChatMessage struct {
	Role        string  `json:"role"`    // system, developer, user, assistant or tool
	Content     string  `json:"content"` // normalized text for accounting and text-only adapters
	ContentNull bool    `json:"-"`
	Name        string  `json:"name,omitempty"`
	Refusal     *string `json:"refusal,omitempty"`
	// ContentParts is non-nil when the client sent content as a multimodal
	// array. json:"-" so default marshaling (audit logs) stays string-only
	// and never leaks base64 image data; upstream builders call
	// OpenAIWireContent / AnthropicImageBlock explicitly. Content then holds
	// the concatenated text parts so size validation and byte metrics keep
	// working unchanged.
	ContentParts []ContentPart `json:"-"`
	ToolCalls    []ToolCall    `json:"tool_calls,omitempty"`   // assistant 轮发起的工具调用(透传上游)
	ToolCallID   string        `json:"tool_call_id,omitempty"` // role=tool 时关联的 assistant tool_call id
	// ReasoningContent 是 thinking 模式下 assistant 轮的推理内容(透传上游)。
	// DeepSeek 要求:带 tool_calls 的 assistant 轮在后续请求中必须原样回传
	// reasoning_content,否则上游 400 拒绝。omitempty 保证非 thinking 会话
	// 的上行 payload 与之前逐字节一致(向后兼容)。其大小有意不计入消息条
	// 数预算(长推理链是合法输入,按内容预算拒绝会误伤),由请求体总上限
	// chatMaxBodyBytes 兜底——与 tool_calls 的处理方式一致。
	ReasoningContent string `json:"reasoning_content,omitempty"`
}

// ToolCall is the OpenAI Chat Completions assistant tool_call shape. The
// server proxies it verbatim upstream — it never parses the contents, only
// bounds message body size (see validateChatMessages). Keeping it structured
// (instead of flattening to text) is what lets the model emit native
// tool_calls instead of mimicking a text "[tool call: ...]" annotation in
// history (which broke tool calling on the built-in model).
type ToolCall struct {
	ID       string           `json:"id"`
	Type     string           `json:"type"` // always "function"
	Function ToolCallFunction `json:"function"`
}

// ToolCallFunction is the function payload of a tool_call. Arguments is a
// JSON-encoded string (the OpenAI streaming-protocol shape), not an object —
// matching what kaya serializes on the client side.
type ToolCallFunction struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

// ChatRequest is the Kaya Chat Completions surface. Omitted stream preserves
// legacy SSE. SessionID is local audit metadata and never leaves the service.
type ChatRequest struct {
	Messages            []ChatMessage              `json:"messages"`
	SessionID           string                     `json:"session_id"`
	Model               string                     `json:"model,omitempty"`
	Tools               []json.RawMessage          `json:"tools,omitempty"`
	ThinkingEnabled     *bool                      `json:"thinking_enabled,omitempty"`
	Stream              *bool                      `json:"stream,omitempty"`
	StreamOptions       map[string]json.RawMessage `json:"stream_options,omitempty"`
	ToolChoice          json.RawMessage            `json:"tool_choice,omitempty"`
	ResponseFormat      json.RawMessage            `json:"response_format,omitempty"`
	MaxTokens           *int64                     `json:"max_tokens,omitempty"`
	MaxCompletionTokens *int64                     `json:"max_completion_tokens,omitempty"`
	Temperature         *float64                   `json:"temperature,omitempty"`
	TopP                *float64                   `json:"top_p,omitempty"`
	ParallelToolCalls   *bool                      `json:"parallel_tool_calls,omitempty"`
	ReasoningEffort     string                     `json:"reasoning_effort,omitempty"`
	Stop                json.RawMessage            `json:"stop,omitempty"`
	Seed                *int64                     `json:"seed,omitempty"`
}

func (r ChatRequest) Streaming() bool { return r.Stream == nil || *r.Stream }

// The 64 MiB HTTP budget covers all text, reasoning, images and tool schemas.
// Keep generous count guards against memory amplification by tiny elements.
const (
	ChatMaxMessages = 8192
	ChatMaxTools    = 1024
)

// ChatMaxSessionIDLen bounds the optional session_id field — it is only an
// audit-log grouping key, so anything longer is rejected rather than stored.
const ChatMaxSessionIDLen = 64

// ChatMaxModelLen bounds the optional model id — it must match a catalog
// entry, and catalog ids are themselves capped at 64 chars (llm.Validate).
const ChatMaxModelLen = 64

// ChatMessageWire keeps the content union separate from the normalized
// ChatMessage. The latter is also used by /v1 translators and audit logs.
type ChatMessageWire struct {
	Role             string          `json:"role"`
	Content          json.RawMessage `json:"content"`
	Name             string          `json:"name,omitempty"`
	Refusal          *string         `json:"refusal,omitempty"`
	ToolCalls        []ToolCall      `json:"tool_calls,omitempty"`
	ToolCallID       string          `json:"tool_call_id,omitempty"`
	ReasoningContent string          `json:"reasoning_content,omitempty"`
}

func (m *ChatMessage) UnmarshalJSON(data []byte) error {
	var wire ChatMessageWire
	if err := json.Unmarshal(data, &wire); err != nil {
		return err
	}
	*m = ChatMessage{Role: wire.Role, ToolCalls: wire.ToolCalls, ToolCallID: wire.ToolCallID, ReasoningContent: wire.ReasoningContent, Name: wire.Name, Refusal: wire.Refusal}
	if len(wire.Content) == 0 || bytes.Equal(wire.Content, []byte("null")) {
		m.ContentNull = true
		return nil
	}
	if wire.Content[0] != '[' {
		return json.Unmarshal(wire.Content, &m.Content)
	}
	var parts []ContentPart
	if err := json.Unmarshal(wire.Content, &parts); err != nil {
		return err
	}
	if len(parts) == 0 {
		return nil
	}
	var sb strings.Builder
	for _, p := range parts {
		switch p.Type {
		case "text":
			sb.WriteString(p.Text)
		case "image_url":
			if p.ImageURL == nil || p.ImageURL.URL == "" {
				return fmt.Errorf("image_url part requires image_url.url")
			}
		default:
			return fmt.Errorf("unsupported content part type %q", p.Type)
		}
	}
	m.ContentParts = parts
	m.Content = sb.String()
	return nil
}

// HasImages reports whether the message carries at least one image part.
func (m *ChatMessage) HasImages() bool {
	for _, p := range m.ContentParts {
		if p.Type == "image_url" {
			return true
		}
	}
	return false
}

// MessagesHaveImages is the vision-gate trigger for a whole request.
func MessagesHaveImages(messages []ChatMessage) bool {
	for i := range messages {
		if messages[i].HasImages() {
			return true
		}
	}
	return false
}

// OpenAIWireContent returns the OpenAI wire form of the message content: the
// plain string, or the parts array when ContentParts is set.
func (m ChatMessage) OpenAIWireContent() any {
	if m.ContentNull {
		return nil
	}
	if m.ContentParts == nil {
		return m.Content
	}
	parts := make([]any, 0, len(m.ContentParts))
	for _, p := range m.ContentParts {
		switch p.Type {
		case "text":
			parts = append(parts, map[string]any{"type": "text", "text": p.Text})
		case "image_url":
			// 防御性跳过:Unmarshal 保证 image_url part 的 ImageURL 非 nil,
			// 这里保护进程内手工构造 ContentParts 的调用方。
			if p.ImageURL == nil {
				continue
			}
			img := map[string]any{"url": p.ImageURL.URL}
			if p.ImageURL.Detail != "" {
				img["detail"] = p.ImageURL.Detail
			}
			parts = append(parts, map[string]any{"type": "image_url", "image_url": img})
		}
	}
	return parts
}

// AnthropicImageBlock converts one image_url value into an Anthropic image
// block: data URIs become base64 sources (image/jpg normalized to
// image/jpeg), http(s) URLs become url sources. The media type is the
// entry-validated declared type (validated against magic bytes at the edge).
func AnthropicImageBlock(u string) map[string]any {
	if mt, data, ok := ParseDataImageURI(u); ok {
		if mt == "image/jpg" {
			mt = "image/jpeg"
		}
		return map[string]any{"type": "image", "source": map[string]any{"type": "base64", "media_type": mt, "data": data}}
	}
	return map[string]any{"type": "image", "source": map[string]any{"type": "url", "url": u}}
}

// AnthropicUserBlocks builds the Anthropic user-turn content blocks: one text
// block for legacy string content (byte-identical to the pre-multimodal
// shape), or one block per part for multimodal messages. Shared by both
// Anthropic adapters (internal/llm, internal/inference/providers) so their
// user-turn translation stays identical. A nil ImageURL is skipped
// defensively — Unmarshal guarantees non-nil, in-process constructors may not.
func AnthropicUserBlocks(m ChatMessage) []any {
	if m.ContentParts == nil {
		return []any{map[string]any{"type": "text", "text": m.Content}}
	}
	blocks := make([]any, 0, len(m.ContentParts))
	for _, p := range m.ContentParts {
		switch p.Type {
		case "text":
			blocks = append(blocks, map[string]any{"type": "text", "text": p.Text})
		case "image_url":
			if p.ImageURL == nil {
				continue
			}
			blocks = append(blocks, AnthropicImageBlock(p.ImageURL.URL))
		}
	}
	return blocks
}

// ParseDataImageURI splits "data:image/png;base64,<data>" into media type and
// payload. ok=false for any other shape (including non-base64 data URIs).
func ParseDataImageURI(u string) (mediaType, data string, ok bool) {
	if !strings.HasPrefix(u, "data:") {
		return "", "", false
	}
	rest := u[len("data:"):]
	i := strings.Index(rest, ";base64,")
	if i <= 0 {
		return "", "", false
	}
	return rest[:i], rest[i+len(";base64,"):], true
}

// IsAllowedImageMediaType gates the data-URI formats we relay upstream. SVG
// is deliberately excluded (scriptable markup, not an image to models).
func IsAllowedImageMediaType(mt string) bool {
	switch mt {
	case "image/png", "image/jpeg", "image/jpg", "image/gif", "image/webp":
		return true
	}
	return false
}

// SniffImageMediaType identifies an image from its decoded magic bytes.
// Returns the canonical MIME type ("image/jpeg" for jpg too) or "" when the
// prefix matches no supported signature. 18 bytes cover every signature.
func SniffImageMediaType(prefix []byte) string {
	switch {
	case len(prefix) >= 8 && bytes.Equal(prefix[:8], []byte("\x89PNG\r\n\x1a\n")):
		return "image/png"
	case len(prefix) >= 3 && prefix[0] == 0xFF && prefix[1] == 0xD8 && prefix[2] == 0xFF:
		return "image/jpeg"
	case len(prefix) >= 6 && (string(prefix[:6]) == "GIF87a" || string(prefix[:6]) == "GIF89a"):
		return "image/gif"
	case len(prefix) >= 12 && string(prefix[:4]) == "RIFF" && string(prefix[8:12]) == "WEBP":
		return "image/webp"
	}
	return ""
}

// Check structural complexity before json.Unmarshal allocates slices of
// messages, calls or parts. A compact array of empty objects or nulls can
// otherwise expand to gigabytes even within the HTTP budget. Count separators
// outside strings only, so prompts, tool arguments and images cost no slots.
func (r *ChatRequest) UnmarshalJSON(data []byte) error {
	const maxSeparators = 128 << 10
	separators := 0
	quoted := false
	for i := 0; i < len(data); i++ {
		switch data[i] {
		case '\\':
			if quoted {
				i++
			}
		case '"':
			quoted = !quoted
		case ',':
			if !quoted {
				separators++
				if separators > maxSeparators {
					return fmt.Errorf("chat request has too many elements")
				}
			}
		}
	}
	type request ChatRequest
	return json.Unmarshal(data, (*request)(r))
}
