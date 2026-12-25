package util

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

var testStateSecret = []byte("test-secret-32-bytes-long-12345678")

func TestIssueOAuthState_RoundTrip(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	tok, err := IssueOAuthState(testStateSecret, "yundian", 2, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	if tok == "" {
		t.Fatal("empty token")
	}
	idx, err := VerifyOAuthState(testStateSecret, tok, "yundian", now.Add(time.Second))
	if err != nil {
		t.Fatalf("verify: %v", err)
	}
	if idx != 2 {
		t.Errorf("callback_index = %d, want 2", idx)
	}
}

func TestIssueOAuthState_Expiry(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	// Just past expiry: must fail.
	if _, err := VerifyOAuthState(testStateSecret, tok, "yundian", now.Add(StateExpiry+time.Second)); !errIs(err, ErrInvalidState) {
		t.Errorf("post-expiry verify err = %v, want ErrInvalidState", err)
	}
	// One second before expiry: must pass.
	if _, err := VerifyOAuthState(testStateSecret, tok, "yundian", now.Add(StateExpiry-time.Second)); err != nil {
		t.Errorf("just-before-expiry verify: %v", err)
	}
}

func TestIssueOAuthState_DistinctNonce(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	seen := make(map[string]struct{}, 16)
	for i := 0; i < 16; i++ {
		tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
		if err != nil {
			t.Fatalf("issue: %v", err)
		}
		if _, dup := seen[tok]; dup {
			t.Fatalf("token collision at i=%d: %s", i, tok)
		}
		seen[tok] = struct{}{}
	}
}

func TestVerifyOAuthState_WrongSecret(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	otherSecret := []byte("a-different-secret-of-the-same-length-")
	if _, err := VerifyOAuthState(otherSecret, tok, "yundian", now.Add(time.Second)); !errIs(err, ErrInvalidState) {
		t.Errorf("wrong-secret verify err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_WrongAppID(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	// Same secret, but the callback handler passes a different appID —
	// simulating an attacker swapping the state onto another app's flow.
	if _, err := VerifyOAuthState(testStateSecret, tok, "yundash", now.Add(time.Second)); !errIs(err, ErrInvalidState) {
		t.Errorf("wrong-appID verify err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_TamperedPayload(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	// Flip one character of the token — signature check must reject it.
	flipped := flipChar(tok)
	if flipped == tok {
		t.Fatal("flipChar did not change the token")
	}
	if _, err := VerifyOAuthState(testStateSecret, flipped, "yundian", now.Add(time.Second)); !errIs(err, ErrInvalidState) {
		t.Errorf("tampered verify err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_BadBase64(t *testing.T) {
	t.Parallel()
	if _, err := VerifyOAuthState(testStateSecret, "!!!not-base64!!!", "yundian", time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("bad base64 err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_WrongLength(t *testing.T) {
	t.Parallel()
	// 60 bytes expected (8+4+16+32). Submit 30 bytes — signature mismatch
	// would fail too, but length check is the first gate and we want it
	// covered explicitly.
	short := strings.Repeat("a", 30)
	if _, err := VerifyOAuthState(testStateSecret, short, "yundian", time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("short token err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_EmptyToken(t *testing.T) {
	t.Parallel()
	if _, err := VerifyOAuthState(testStateSecret, "", "yundian", time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("empty token err = %v, want ErrInvalidState", err)
	}
}

func TestIssueOAuthState_EmptySecret(t *testing.T) {
	t.Parallel()
	if _, err := IssueOAuthState(nil, "yundian", 0, time.Unix(1_700_000_000, 0)); err == nil {
		t.Error("expected error for empty secret")
	}
}

func TestIssueOAuthState_EmptyAppID(t *testing.T) {
	t.Parallel()
	if _, err := IssueOAuthState(testStateSecret, "", 0, time.Unix(1_700_000_000, 0)); err == nil {
		t.Error("expected error for empty appID")
	}
}

func TestIssueOAuthState_NegativeCallbackIndex(t *testing.T) {
	t.Parallel()
	if _, err := IssueOAuthState(testStateSecret, "yundian", -1, time.Unix(1_700_000_000, 0)); err == nil {
		t.Error("expected error for negative callback index")
	}
}

func TestIssueOAuthState_OverflowCallbackIndex(t *testing.T) {
	t.Parallel()
	// 1<<32 = 0x100000000 — one past the uint32 ceiling. Must be rejected.
	if _, err := IssueOAuthState(testStateSecret, "yundian", 1<<32, time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("1<<32 err = %v, want ErrInvalidState", err)
	}
	// 0xFFFFFFFF is the max-valid uint32; regression-proof the bound is `>`
	// (not `>=`). A flip from `>` to `>=` here would silently fail for the
	// largest legitimate callback index.
	if _, err := IssueOAuthState(testStateSecret, "yundian", 0xFFFFFFFF, time.Unix(1_700_000_000, 0)); err != nil {
		t.Errorf("0xFFFFFFFF should be accepted: %v", err)
	}
	// Negative indices are out of range too.
	if _, err := IssueOAuthState(testStateSecret, "yundian", -1, time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("negative err = %v, want ErrInvalidState", err)
	}
}

func TestIssueOAuthState_EmptyInputs(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	if _, err := IssueOAuthState(nil, "yundian", 0, now); !errIs(err, ErrInvalidState) {
		t.Errorf("empty-secret err = %v, want ErrInvalidState", err)
	}
	if _, err := IssueOAuthState(testStateSecret, "", 0, now); !errIs(err, ErrInvalidState) {
		t.Errorf("empty-appID err = %v, want ErrInvalidState", err)
	}
}

func TestVerifyOAuthState_EmptySecret(t *testing.T) {
	t.Parallel()
	if _, err := VerifyOAuthState(nil, "irrelevant", "yundian", time.Unix(1_700_000_000, 0)); !errIs(err, ErrInvalidState) {
		t.Errorf("empty-secret verify err = %v, want ErrInvalidState", err)
	}
}

// flipChar returns the input with one base64url character replaced. Used to
// confirm any mutation of the token breaks the signature.
func flipChar(s string) string {
	if s == "" {
		return "A"
	}
	b := []byte(s)
	if b[0] == 'A' {
		b[0] = 'B'
	} else {
		b[0] = 'A'
	}
	return string(b)
}

func errIs(err, target error) bool {
	return err != nil && (err == target || strings.Contains(err.Error(), target.Error()))
}

// TestVerifyOAuthState_ConcurrentReplay admits exactly one winner: a captured
// state verified concurrently N times within its expiry window must succeed
// once and fail N-1 times. Guards the Load-then-Store TOCTOU that let two
// simultaneous first-uses both pass the replay gate.
func TestVerifyOAuthState_ConcurrentReplay(t *testing.T) {
	t.Parallel()
	// Real wall-clock times: rememberNonce compares entry expiry against
	// time.Now(), so a fake past clock would read every fresh entry as a
	// stale leftover and defeat the guard under test.
	now := time.Now()
	tok, err := IssueOAuthState(testStateSecret, "yundian", 0, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}

	const n = 32
	var wg sync.WaitGroup
	var successes int32
	wg.Add(n)
	for i := 0; i < n; i++ {
		go func() {
			defer wg.Done()
			if _, err := VerifyOAuthState(testStateSecret, tok, "yundian", time.Now()); err == nil {
				atomic.AddInt32(&successes, 1)
			}
		}()
	}
	wg.Wait()
	if successes != 1 {
		t.Errorf("concurrent replays succeeded %d times, want exactly 1", successes)
	}
}

func TestIssueAndVerifyOAuthStateWithClientState_V1BackwardsCompat(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)

	// Empty clientState must produce the exact 60-byte v1 wire format.
	tok, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 3, "", now)
	if err != nil {
		t.Fatalf("issue empty clientState: %v", err)
	}
	raw, err := base64.RawURLEncoding.DecodeString(tok)
	if err != nil {
		t.Fatalf("decode token: %v", err)
	}
	if len(raw) != 60 {
		t.Fatalf("v1 decoded len = %d, want 60", len(raw))
	}

	// Verifiable by VerifyOAuthStateWithClientState (returns empty clientState).
	idx, cs, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", now.Add(time.Second))
	if err != nil {
		t.Fatalf("verify v1 via WithClientState: %v", err)
	}
	if idx != 3 || cs != "" {
		t.Errorf("got (idx=%d, clientState=%q), want (3, \"\")", idx, cs)
	}

	// Token issued by legacy IssueOAuthState is also accepted by VerifyOAuthStateWithClientState.
	legacyTok, err := IssueOAuthState(testStateSecret, "manan-intl", 1, now)
	if err != nil {
		t.Fatalf("legacy issue: %v", err)
	}
	idx, cs, err = VerifyOAuthStateWithClientState(testStateSecret, legacyTok, "manan-intl", now.Add(time.Second))
	if err != nil {
		t.Fatalf("verify legacy via WithClientState: %v", err)
	}
	if idx != 1 || cs != "" {
		t.Errorf("legacy got (idx=%d, clientState=%q), want (1, \"\")", idx, cs)
	}

	// Token issued by IssueOAuthStateWithClientState with empty clientState is
	// also accepted by legacy VerifyOAuthState (rolling-upgrade compatibility).
	tok2, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 2, "", now)
	if err != nil {
		t.Fatalf("issue empty clientState #2: %v", err)
	}
	idx, err = VerifyOAuthState(testStateSecret, tok2, "manan-intl", now.Add(time.Second))
	if err != nil {
		t.Fatalf("legacy verify of empty-clientState token: %v", err)
	}
	if idx != 2 {
		t.Errorf("legacy verify idx = %d, want 2", idx)
	}
}

func TestIssueAndVerifyOAuthStateWithClientState_V2RoundTrip(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	hex64 := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	max128 := "Aa0._~-" + strings.Repeat("Z9._~-", 20) + "x" // 7 + 120 + 1 = 128 bytes
	if len(max128) != 128 {
		t.Fatalf("test fixture len = %d, want 128", len(max128))
	}

	cases := []struct {
		name        string
		callbackIdx int
		clientState string
	}{
		{"min 1 byte", 0, "a"},
		{"64-hex nonce", 2, hex64},
		{"max 128 bytes with all unreserved chars", 7, max128},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			tok, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", tc.callbackIdx, tc.clientState, now)
			if err != nil {
				t.Fatalf("issue: %v", err)
			}
			raw, err := base64.RawURLEncoding.DecodeString(tok)
			if err != nil {
				t.Fatalf("decode: %v", err)
			}
			wantLen := 63 + len(tc.clientState)
			if len(raw) != wantLen {
				t.Fatalf("v2 raw len = %d, want %d", len(raw), wantLen)
			}
			if raw[0] != 0x02 {
				t.Fatalf("v2 version byte = 0x%02x, want 0x02", raw[0])
			}

			// v1-only VerifyOAuthState must reject v2 tokens (protects WeChat & v1-only callers).
			if _, err := VerifyOAuthState(testStateSecret, tok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
				t.Errorf("legacy VerifyOAuthState accepted v2 token: err = %v, want ErrInvalidState", err)
			}

			idx, gotState, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", now.Add(time.Second))
			if err != nil {
				t.Fatalf("verify: %v", err)
			}
			if idx != tc.callbackIdx {
				t.Errorf("callbackIndex = %d, want %d", idx, tc.callbackIdx)
			}
			if gotState != tc.clientState {
				t.Errorf("clientState = %q, want %q", gotState, tc.clientState)
			}
		})
	}
}

func TestIssueOAuthStateWithClientState_InvalidClientState(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)

	if err := ValidateClientState(""); !errors.Is(err, ErrInvalidClientState) {
		t.Errorf("ValidateClientState(\"\") = %v, want ErrInvalidClientState", err)
	}

	invalid := []struct {
		name  string
		state string
	}{
		{"too long 129 bytes", strings.Repeat("a", 129)},
		{"contains space", "abc def"},
		{"leading space", " abc"},
		{"tab", "abc\tdef"},
		{"newline", "abc\ndef"},
		{"carriage return", "abc\rdef"},
		{"nul byte", "abc\x00def"},
		{"ampersand", "abc&token=evil"},
		{"hash", "abc#frag"},
		{"equals", "abc=def"},
		{"question mark", "abc?x=1"},
		{"slash", "abc/def"},
		{"plus", "abc+def"},
		{"percent", "abc%20def"},
		{"non-ASCII utf8", "state-状态"},
	}

	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			if err := ValidateClientState(tc.state); !errors.Is(err, ErrInvalidClientState) {
				t.Errorf("ValidateClientState(%q) = %v, want ErrInvalidClientState", tc.state, err)
			}
			if _, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 0, tc.state, now); !errors.Is(err, ErrInvalidClientState) {
				t.Errorf("IssueOAuthStateWithClientState(%q) = %v, want ErrInvalidClientState", tc.state, err)
			}
		})
	}
}

func TestVerifyOAuthStateWithClientState_V2TamperTruncateWrongAppAndExpiry(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	clientState := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	tok, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 1, clientState, now)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	raw, err := base64.RawURLEncoding.DecodeString(tok)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}

	t.Run("tampered clientState byte rejected", func(t *testing.T) {
		mut := append([]byte(nil), raw...)
		mut[31] ^= 0x01 // first byte of clientState
		mutTok := base64.RawURLEncoding.EncodeToString(mut)
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, mutTok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("err = %v, want ErrInvalidState", err)
		}
	})

	t.Run("tampered version byte rejected", func(t *testing.T) {
		mut := append([]byte(nil), raw...)
		mut[0] = 0x03
		mutTok := base64.RawURLEncoding.EncodeToString(mut)
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, mutTok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("err = %v, want ErrInvalidState", err)
		}
	})

	t.Run("truncated v2 payload rejected", func(t *testing.T) {
		for _, cut := range []int{len(raw) - 1, 63, 61, 60, 32} {
			truncTok := base64.RawURLEncoding.EncodeToString(raw[:cut])
			if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, truncTok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
				t.Errorf("cut=%d: err = %v, want ErrInvalidState", cut, err)
			}
		}
	})

	t.Run("oversized token rejected", func(t *testing.T) {
		big := make([]byte, 192)
		big[0] = 0x02
		bigTok := base64.RawURLEncoding.EncodeToString(big)
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, bigTok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("err = %v, want ErrInvalidState", err)
		}
	})

	t.Run("signed v2 with mismatched length or invalid clientState rejected", func(t *testing.T) {
		// Craft a syntactically valid HMAC with mismatched embedded client_state_len
		payload := make([]byte, 31+4)
		payload[0] = 0x02
		binary.BigEndian.PutUint64(payload[1:9], uint64(now.Add(StateExpiry).Unix()))
		binary.BigEndian.PutUint32(payload[9:13], 0)
		binary.BigEndian.PutUint16(payload[29:31], 3) // claims 3, actual 4
		copy(payload[31:], "abcd")
		sig := signState(testStateSecret, payload, "manan-intl")
		forged := base64.RawURLEncoding.EncodeToString(append(payload, sig...))
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, forged, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("mismatched len err = %v, want ErrInvalidState", err)
		}

		// Craft a syntactically valid HMAC with disallowed char in clientState
		payload2 := make([]byte, 31+4)
		payload2[0] = 0x02
		binary.BigEndian.PutUint64(payload2[1:9], uint64(now.Add(StateExpiry).Unix()))
		binary.BigEndian.PutUint16(payload2[29:31], 4)
		copy(payload2[31:], "ab&d")
		sig2 := signState(testStateSecret, payload2, "manan-intl")
		forged2 := base64.RawURLEncoding.EncodeToString(append(payload2, sig2...))
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, forged2, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("invalid char in signed payload err = %v, want ErrInvalidState", err)
		}
	})

	t.Run("wrong appID and cross-provider binding rejected", func(t *testing.T) {
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "caksur-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("wrong appID err = %v, want ErrInvalidState", err)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "google:manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("github->google cross-provider err = %v, want ErrInvalidState", err)
		}
		googleTok, err := IssueOAuthStateWithClientState(testStateSecret, "google:manan-intl", 0, clientState, now)
		if err != nil {
			t.Fatalf("issue google v2: %v", err)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, googleTok, "manan-intl", now.Add(time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("google->github cross-provider err = %v, want ErrInvalidState", err)
		}
		// Still verifies cleanly under its own binding.
		if idx, got, err := VerifyOAuthStateWithClientState(testStateSecret, googleTok, "google:manan-intl", now.Add(time.Second)); err != nil || idx != 0 || got != clientState {
			t.Errorf("google own verify = (%d, %q, %v), want (0, %q, nil)", idx, got, err, clientState)
		}
	})

	t.Run("expiry enforced", func(t *testing.T) {
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", now.Add(StateExpiry+time.Second)); !errors.Is(err, ErrInvalidState) {
			t.Errorf("expired err = %v, want ErrInvalidState", err)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", now.Add(StateExpiry-time.Second)); err != nil {
			t.Errorf("just-before-expiry err = %v, want nil", err)
		}
	})

	t.Run("empty secret, empty appID, bad base64 rejected", func(t *testing.T) {
		if _, _, err := VerifyOAuthStateWithClientState(nil, tok, "manan-intl", now); !errors.Is(err, ErrInvalidState) {
			t.Errorf("empty secret err = %v, want ErrInvalidState", err)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "", now); !errors.Is(err, ErrInvalidState) {
			t.Errorf("empty appID err = %v, want ErrInvalidState", err)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, "!!!bad!!!", "manan-intl", now); !errors.Is(err, ErrInvalidState) {
			t.Errorf("bad base64 err = %v, want ErrInvalidState", err)
		}
	})
}

func TestVerifyOAuthStateWithClientState_V2ReplayAndConcurrentReplay(t *testing.T) {
	t.Parallel()
	now := time.Now()
	clientState := "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

	t.Run("sequential replay rejected", func(t *testing.T) {
		tok, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 0, clientState, now)
		if err != nil {
			t.Fatalf("issue: %v", err)
		}
		idx, cs, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", time.Now())
		if err != nil || idx != 0 || cs != clientState {
			t.Fatalf("first verify = (%d, %q, %v), want (0, %q, nil)", idx, cs, err, clientState)
		}
		if _, _, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", time.Now()); !errors.Is(err, ErrInvalidState) {
			t.Errorf("second verify err = %v, want ErrInvalidState", err)
		}
	})

	t.Run("concurrent replay admits exactly one winner", func(t *testing.T) {
		tok, err := IssueOAuthStateWithClientState(testStateSecret, "manan-intl", 1, clientState, now)
		if err != nil {
			t.Fatalf("issue: %v", err)
		}
		const n = 32
		var wg sync.WaitGroup
		var successes int32
		wg.Add(n)
		for i := 0; i < n; i++ {
			go func() {
				defer wg.Done()
				if idx, cs, err := VerifyOAuthStateWithClientState(testStateSecret, tok, "manan-intl", time.Now()); err == nil && idx == 1 && cs == clientState {
					atomic.AddInt32(&successes, 1)
				}
			}()
		}
		wg.Wait()
		if successes != 1 {
			t.Errorf("concurrent v2 replays succeeded %d times, want exactly 1", successes)
		}
	})
}
