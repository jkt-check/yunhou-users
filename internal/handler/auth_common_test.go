package handler

import (
	"encoding/json"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/yunhou/users/internal/service"
)

// buildCallbackRedirectURL tests — moved from auth_github_test.go when
// the function was lifted to auth_common.go so /auth/github/callback and
// /auth/wechat/callback share one canonical implementation.

func TestBuildCallbackRedirectURL_EmptyResponse(t *testing.T) {
	got := buildCallbackRedirectURL("https://yundian.com/cb", nil)
	if !strings.HasPrefix(got, "https://yundian.com/cb#") {
		t.Errorf("got = %q", got)
	}
}

func TestBuildCallbackRedirectURL_FullResponse(t *testing.T) {
	resp := &service.LoginResponse{
		AccessToken:  "a",
		RefreshToken: "r",
		User:         service.UserInfo{ID: "u-1"},
		Subscription: &service.SubscriptionInfo{HasAccess: true},
	}
	got := buildCallbackRedirectURL("https://yundian.com/cb", resp)
	if !strings.Contains(got, "token=a") || !strings.Contains(got, "refresh_token=r") ||
		!strings.Contains(got, "user_id=u-1") || !strings.Contains(got, "has_access=true") {
		t.Errorf("got = %q", got)
	}
}

func TestBuildCallbackRedirectURL_NoAccess(t *testing.T) {
	resp := &service.LoginResponse{
		Subscription: &service.SubscriptionInfo{HasAccess: false},
	}
	got := buildCallbackRedirectURL("https://yundian.com/cb", resp)
	if !strings.Contains(got, "has_access=false") {
		t.Errorf("got = %q", got)
	}
}

func TestBuildCallbackRedirectURL_PartialResponse(t *testing.T) {
	resp := &service.LoginResponse{AccessToken: "only-access"}
	got := buildCallbackRedirectURL("https://yundian.com/cb", resp)
	if !strings.Contains(got, "token=only-access") {
		t.Errorf("got = %q", got)
	}
	if strings.Contains(got, "refresh_token") {
		t.Errorf("got = %q, should not contain refresh_token", got)
	}
}

func TestBuildCallbackRedirectURL_BadURL(t *testing.T) {
	resp := &service.LoginResponse{AccessToken: "x"}
	got := buildCallbackRedirectURL("://bad-url", resp)
	if got != "://bad-url" {
		t.Errorf("bad URL should be returned as-is, got %q", got)
	}
}

func TestRedirectWithFragment_EncodesValues(t *testing.T) {
	frag := url.Values{}
	frag.Set("error", "auth_failed")
	frag.Set("reason", "wechat_upstream")
	got := redirectWithFragment("https://bff.example.com/cb", frag)
	want := "https://bff.example.com/cb#error=auth_failed&reason=wechat_upstream"
	if got != want {
		t.Errorf("got = %q, want %q", got, want)
	}
}

func TestRedirectWithFragment_BadURL(t *testing.T) {
	frag := url.Values{}
	frag.Set("error", "x")
	got := redirectWithFragment("://bad-url", frag)
	if got != "://bad-url" {
		t.Errorf("bad URL should be returned as-is, got %q", got)
	}
}

// TestRedirectWithFragment_NoLeadingAmpersand pins the contract that
// the post-login error redirect produces the canonical fragment shape
// (`<base>#error=...&reason=...`). The pre-fix code assembled
// "buildCallbackRedirectURL(base, nil) + \"&\" + encoded", which
// produced `<base>#&error=...` — the leading `&` is a parser trap.
func TestRedirectWithFragment_NoLeadingAmpersand(t *testing.T) {
	frag := url.Values{}
	frag.Set("error", "auth_failed")
	frag.Set("reason", "wechat_no_unionid")
	got := redirectWithFragment("https://bff.example.com/cb", frag)
	if strings.Contains(got, "#&") {
		t.Errorf("got %q contains leading-`&` (the bug we're guarding against)", got)
	}
}

func TestRedirectWithErrorFragment_BuildsAuthFailedShape(t *testing.T) {
	got := redirectWithErrorFragment("https://bff.example.com/cb", "auth_failed", "user_suspended")
	want := "https://bff.example.com/cb#error=auth_failed&reason=user_suspended"
	if got != want {
		t.Errorf("got = %q, want %q", got, want)
	}
}

// TestLoginResponse_SubscriptionExpiresAt_AlwaysPresent pins the contract
// that subscription.expires_at serializes as `null` (not absent) when the
// subscription has no expiry — the BFF relies on the field always being
// present so it can render the "no expiry" state in the UI.
func TestLoginResponse_SubscriptionExpiresAt_AlwaysPresent(t *testing.T) {
	resp := &service.LoginResponse{
		AccessToken:  "tok",
		RefreshToken: "rt",
		User:         service.UserInfo{ID: "u-1"},
		Subscription: &service.SubscriptionInfo{
			PlanID:         "monthly",
			HasAccess:      true,
			IsAcceptingNew: true,
			ExpiresAt:      nil,
		},
	}
	raw, err := json.Marshal(resp)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if !strings.Contains(string(raw), `"expires_at":null`) {
		t.Errorf(`expected "expires_at":null in JSON, got: %s`, raw)
	}
}

func TestLoginResponse_SubscriptionExpiresAt_RFC3339Serialization(t *testing.T) {
	when := time.Date(2027, 1, 15, 12, 30, 45, 0, time.UTC)
	resp := &service.LoginResponse{
		User:         service.UserInfo{ID: "u-1"},
		Subscription: &service.SubscriptionInfo{PlanID: "monthly", HasAccess: true, ExpiresAt: &when},
	}
	raw, err := json.Marshal(resp)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if !strings.Contains(string(raw), `"expires_at":"2027-01-15T12:30:45Z"`) {
		t.Errorf("expected RFC3339 expires_at, got: %s", raw)
	}
}

func TestBuildCallbackRedirectURLWithState_DualMode(t *testing.T) {
	resp := &service.LoginResponse{
		AccessToken:  "acc",
		RefreshToken: "ref",
		User:         service.UserInfo{ID: "u-1"},
		Subscription: &service.SubscriptionInfo{HasAccess: true},
	}

	t.Run("empty clientState omits state key", func(t *testing.T) {
		got := buildCallbackRedirectURLWithState("https://staging.yunhou.ai/auth/manan-bridge", resp, "")
		parsed, err := url.Parse(got)
		if err != nil {
			t.Fatalf("parse: %v", err)
		}
		frag, err := url.ParseQuery(parsed.Fragment)
		if err != nil {
			t.Fatalf("parse fragment: %v", err)
		}
		if frag.Has("state") {
			t.Errorf("fragment unexpectedly contains state: %q", parsed.Fragment)
		}
		if frag.Get("token") != "acc" || frag.Get("refresh_token") != "ref" || frag.Get("user_id") != "u-1" || frag.Get("has_access") != "true" {
			t.Errorf("unexpected fragment: %v", frag)
		}
	})

	t.Run("non-empty clientState appends state at top level of fragment", func(t *testing.T) {
		cs := "0123456789abcdef._~-AZ"
		got := buildCallbackRedirectURLWithState("https://staging.yunhou.ai/auth/manan-bridge", resp, cs)
		parsed, err := url.Parse(got)
		if err != nil {
			t.Fatalf("parse: %v", err)
		}
		frag, err := url.ParseQuery(parsed.Fragment)
		if err != nil {
			t.Fatalf("parse fragment: %v", err)
		}
		if frag.Get("state") != cs {
			t.Errorf("state = %q, want %q (raw fragment: %q)", frag.Get("state"), cs, parsed.Fragment)
		}
		if !strings.Contains(parsed.Fragment, "state="+cs) {
			t.Errorf("raw fragment = %q, want unescaped state=%s", parsed.Fragment, cs)
		}
	})

	t.Run("nil response with clientState preserves state in fragment", func(t *testing.T) {
		got := buildCallbackRedirectURLWithState("https://staging.yunhou.ai/auth/manan-bridge", nil, "abc123")
		if got != "https://staging.yunhou.ai/auth/manan-bridge#state=abc123" {
			t.Errorf("got = %q, want https://staging.yunhou.ai/auth/manan-bridge#state=abc123", got)
		}
	})

	t.Run("bad url returned as-is", func(t *testing.T) {
		if got := buildCallbackRedirectURLWithState("://bad-url", resp, "abc123"); got != "://bad-url" {
			t.Errorf("got = %q, want ://bad-url", got)
		}
	})
}

func TestRedirectWithErrorFragmentWithState_DualMode(t *testing.T) {
	t.Run("empty clientState omits state key", func(t *testing.T) {
		got := redirectWithErrorFragmentWithState("https://staging.yunhou.ai/auth/manan-bridge/google", "auth_failed", "google_upstream", "")
		parsed, _ := url.Parse(got)
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Has("state") {
			t.Errorf("fragment unexpectedly contains state: %q", parsed.Fragment)
		}
		if frag.Get("error") != "auth_failed" || frag.Get("reason") != "google_upstream" {
			t.Errorf("unexpected fragment: %v", frag)
		}
	})

	t.Run("non-empty clientState includes state key", func(t *testing.T) {
		cs := "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
		got := redirectWithErrorFragmentWithState("https://staging.yunhou.ai/auth/manan-bridge/google", "auth_failed", "app_disabled", cs)
		parsed, _ := url.Parse(got)
		frag, _ := url.ParseQuery(parsed.Fragment)
		if frag.Get("error") != "auth_failed" || frag.Get("reason") != "app_disabled" || frag.Get("state") != cs {
			t.Errorf("unexpected fragment: %v", frag)
		}
	})
}
