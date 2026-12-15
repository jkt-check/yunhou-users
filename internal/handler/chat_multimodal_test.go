package handler

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/yunhou/users/internal/model"
)

// pngDataURI 是一个 magic bytes 合法的 1x1 PNG 前缀（完整图片不需要——
// 校验只嗅探前 18 字节）。
func pngDataURI(t *testing.T) string {
	t.Helper()
	prefix := []byte("\x89PNG\r\n\x1a\n" + "fakedata")
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(prefix)
}

func mustPartsMsg(t *testing.T, raw string) model.ChatMessage {
	t.Helper()
	var m model.ChatMessage
	if err := m.UnmarshalJSON([]byte(raw)); err != nil {
		t.Fatal(err)
	}
	return m
}

func TestValidateChatMessages_AcceptsImageInUserTurn(t *testing.T) {
	msgs := []model.ChatMessage{
		{Role: "system", Content: "sys"},
		mustPartsMsg(t, `{"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"`+pngDataURI(t)+`"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "" {
		t.Fatalf("rejected: %s", msg)
	}
}

func TestValidateChatMessages_RejectsImageOutsideUser(t *testing.T) {
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"system","content":[{"type":"image_url","image_url":{"url":"https://x.test/a.png"}}]}`),
		{Role: "user", Content: "hi"},
	}
	if msg := validateChatMessages(msgs); msg != "image parts are only allowed in user and tool messages" {
		t.Fatalf("msg=%q", msg)
	}
}

func TestValidateChatMessages_RejectsBadImageURL(t *testing.T) {
	for _, u := range []string{"ftp://x/a.png", "data:image/png;base64,", "notaurl", "data:text/html;base64,PHN2Zz4="} {
		msgs := []model.ChatMessage{
			mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"`+u+`"}}]}`),
		}
		if msg := validateChatMessages(msgs); msg != "invalid image_url" {
			t.Fatalf("%s: msg=%q", u, msg)
		}
	}
}

func TestValidateChatMessages_RejectsMagicBytesMismatch(t *testing.T) {
	// 声明 png，实际是 JPEG 字节
	jpg := "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0})
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"`+jpg+`"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "invalid image data" {
		t.Fatalf("msg=%q", msg)
	}
	// 声明 png，实际不是任何图片
	notImg := "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("just text here..."))
	msgs = []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"`+notImg+`"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "invalid image data" {
		t.Fatalf("msg=%q", msg)
	}
}

func TestValidateChatMessages_RejectsUndecodableBase64AsInvalidURL(t *testing.T) {
	// base64 前缀无法解码是 data URI 形态错误（invalid image_url）；只有
	// 解码成功但 magic bytes 不匹配才是 invalid image data。
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,!!!not-base64!!!"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "invalid image_url" {
		t.Fatalf("msg=%q", msg)
	}
}

func TestValidateChatMessages_AcceptsEmptyTextOnlyParts(t *testing.T) {
	for _, raw := range []string{
		`{"role":"user","content":[{"type":"text","text":""}]}`,
		`{"role":"user","content":[{"type":"text","text":""},{"type":"text","text":""}]}`,
		`{"role":"user","content":[]}`,
	} {
		msgs := []model.ChatMessage{mustPartsMsg(t, raw)}
		if msg := validateChatMessages(msgs); msg != "" {
			t.Fatalf("%s: msg=%q", raw, msg)
		}
	}
}

func TestValidateChatMessages_EmptyTextPartWithImagePasses(t *testing.T) {
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"text","text":""},{"type":"image_url","image_url":{"url":"https://x.test/a.png"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "" {
		t.Fatalf("rejected: %s", msg)
	}
}

func TestValidateChatMessages_LargeImages(t *testing.T) {
	uri := "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\n"+strings.Repeat("x", 1<<20)))
	part := `{"type":"image_url","image_url":{"url":"` + uri + `"}}`
	msgs := []model.ChatMessage{mustPartsMsg(t, `{"role":"user","content":[`+strings.Repeat(part+",", 5)+part+`]}`)}
	if msg := validateChatMessages(msgs); msg != "" {
		t.Fatal(msg)
	}
}

func TestValidateChatMessages_PureImageMessageIsContent(t *testing.T) {
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://x.test/a.png"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "" {
		t.Fatalf("rejected: %s", msg)
	}
}

// 声明 image/jpg + 真实 JPEG magic bytes 必须放行：sniff 返回规范名
// image/jpeg，normalizeImageMediaType 把声明的 jpg 归一后再比对（jpg ≡ jpeg）。
func TestValidateChatMessages_AcceptsDeclaredJpgWithJpegBytes(t *testing.T) {
	jpg := "data:image/jpg;base64," + base64.StdEncoding.EncodeToString([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0})
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"image_url","image_url":{"url":"`+jpg+`"}}]}`),
	}
	if msg := validateChatMessages(msgs); msg != "" {
		t.Fatalf("rejected: %s", msg)
	}
}

func TestNormalizeImageMediaType(t *testing.T) {
	cases := []struct{ in, want string }{
		{"image/jpg", "image/jpeg"},  // 归一化：jpg ≡ jpeg（sniff 只产规范名）
		{"image/jpeg", "image/jpeg"}, // 已规范：原样返回
		{"image/png", "image/png"},
		{"image/gif", "image/gif"},
		{"image/webp", "image/webp"},
	}
	for _, tc := range cases {
		if got := normalizeImageMediaType(tc.in); got != tc.want {
			t.Errorf("normalizeImageMediaType(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestChatTotalBytesCountsImages(t *testing.T) {
	msgs := []model.ChatMessage{
		mustPartsMsg(t, `{"role":"user","content":[{"type":"text","text":"ab"},{"type":"image_url","image_url":{"url":"https://x.test/a.png"}}]}`),
	}
	want := len("ab") + len("https://x.test/a.png")
	if got := chatTotalBytes(msgs); got != want {
		t.Fatalf("got %d want %d", got, want)
	}
}
