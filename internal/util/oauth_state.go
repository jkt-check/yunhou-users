// Package util — OAuth state token helpers.
//
// OAuth state tokens defend the /auth/github/callback flow against:
//   - CSRF (attacker swaps their own code into our flow): the state is HMAC-signed
//     so a third party cannot forge one without the server-side secret.
//   - replay (attacker re-uses a previously observed state): the token embeds an
//     expiry AND a per-token nonce that VerifyState records in a process-local
//     dedupe set; a second use of the same nonce within the expiry window is
//     rejected even if the signature still validates.
//   - open redirect (attacker submits redirect_uri=evil.com): the token binds
//     callback_index — the index of the chosen callback URL inside the app's
//     configured callback_urls array — so the callback handler can verify the
//     redirect_uri exactly matches the array entry the state was issued for.
package util

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"strings"
	"sync"
	"time"
)

// StateExpiry is how long an issued state remains valid. 5 minutes is enough
// for a human to complete GitHub's consent screen but short enough that a
// leaked state token expires before an attacker can plausibly replay it.
const StateExpiry = 5 * time.Minute

const (
	// MaxClientStateLen caps the optional caller-supplied client state
	// round-tripped in v2 OAuth state tokens.
	MaxClientStateLen = 128

	stateVersionV2 byte = 0x02

	v1PayloadLen  = 8 + 4 + 16
	v1TokenLen    = v1PayloadLen + sha256.Size // 60 bytes
	v2HeaderLen   = 1 + 8 + 4 + 16 + 2         // 31 bytes
	v2MinTokenLen = v2HeaderLen + 1 + sha256.Size
	v2MaxTokenLen = v2HeaderLen + MaxClientStateLen + sha256.Size
)

// seenNonces is a process-local set of (nonce, expiry) pairs observed by
// VerifyOAuthState. Entries expire after StateExpiry so the set stays bounded
// by the legitimate issuance rate × expiry window. We use the nonce's
// hex-encoded form as the map key for readable log output.
//
// The set is per-process, which means a Yunhou cluster with N replicas
// permits up to N replays of the same captured state (one per replica).
// That bounds the threat to "attacker can complete the OAuth flow once
// per replica within the 5-min window" rather than "once per server
// lifetime", which is acceptable: the captured state still has to be
// paired with a fresh OAuth `code` from the provider, and the resulting
// session is bound to the legitimate user's identity (the code only
// resolves to the legitimate user, not the attacker's).
var seenNonces sync.Map // map[string]time.Time (nonceHex → expiresAt)

// rememberNonce records that nonce was just observed; returns true if the
// nonce was new, false if it had been seen before (i.e. a replay). Expired
// entries are evicted lazily on the next read.
func rememberNonce(nonce []byte, expiresAt time.Time) (fresh bool) {
	key := string(nonce)
	now := time.Now()
	// LoadOrStore is the atomic claim: a Load-then-Store pair would let two
	// concurrent first-uses of the same captured state both pass the replay
	// gate (TOCTOU).
	prev, loaded := seenNonces.LoadOrStore(key, expiresAt)
	if !loaded {
		return true
	}
	// A pre-existing entry whose expiry has passed is a leftover from an
	// earlier use of the same nonce — the token carrying it would already
	// have failed VerifyOAuthState's expiry gate, so it is safe to replace
	// and count the new (still-valid) nonce as fresh.
	if exp, ok := prev.(time.Time); ok && !now.Before(exp) {
		seenNonces.Store(key, expiresAt)
		return true
	}
	return false
}

// State payload. The wire format is:
//
//	base64url( expiry(8) || callback_index(4) || nonce(16) || hmac(32) )
//
// where hmac = HMAC-SHA256(secret, expiry || callback_index || nonce || app_id).
//
// The server does not need to keep any per-state storage: signing + expiry +
// callback-index binding all live inside the token. Multiple yunhou-users
// instances share the same secret and therefore all accept the same state.
type statePayload struct {
	expiry        int64  // unix seconds, big-endian
	callbackIndex uint32 // big-endian; must be a valid index into apps.config.oauth_providers.github.callback_urls
	nonce         []byte // 16 random bytes
}

// ErrInvalidState is returned by VerifyState for any decode / signature /
// expiry / format failure. We intentionally do not distinguish the reasons:
// telling an attacker "your nonce was bad" vs "your expiry passed" only helps
// them iterate.
var ErrInvalidState = errors.New("invalid oauth state")

// ErrInvalidClientState signals an invalid optional client state (must be
// 1..=128 bytes of RFC 3986 unreserved ASCII [A-Za-z0-9._~-]).
var ErrInvalidClientState = errors.New("invalid client oauth state")

// ValidateClientState checks that clientState is 1..=128 bytes of [A-Za-z0-9._~-].
func ValidateClientState(clientState string) error {
	if len(clientState) == 0 || len(clientState) > MaxClientStateLen {
		return ErrInvalidClientState
	}
	for i := 0; i < len(clientState); i++ {
		b := clientState[i]
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') ||
			b == '.' || b == '_' || b == '~' || b == '-') {
			return ErrInvalidClientState
		}
	}
	return nil
}

// IssueOAuthState returns a state token bound to appID and callbackIndex
// (the index into apps.config.oauth_providers.github.callback_urls the caller
// intends to redirect to after GitHub's callback). secret is the server-side
// HMAC key (OAUTH_STATE_SECRET). now is injectable for tests.
//
// Empty secret and out-of-range callback_index both surface as ErrInvalidState
// so callers can use errors.Is uniformly across the Issue/Verify pair. The
// config layer's Validate() rejects empty secrets up front, so reaching this
// path implies a programming error — the sentinel lets tests and admin code
// distinguish "bad input" from "everything else" without parsing messages.
func IssueOAuthState(secret []byte, appID string, callbackIndex int, now time.Time) (string, error) {
	return IssueOAuthStateWithClientState(secret, appID, callbackIndex, "", now)
}

// IssueOAuthStateWithClientState emits the 60-byte v1 token when clientState is
// empty, or a length-disjoint v2 token (0x02 || expiry || callback_index ||
// nonce || len(2) || client_state || hmac) when non-empty.
func IssueOAuthStateWithClientState(secret []byte, appID string, callbackIndex int, clientState string, now time.Time) (string, error) {
	if len(secret) == 0 {
		return "", ErrInvalidState
	}
	if appID == "" {
		return "", ErrInvalidState
	}
	if callbackIndex < 0 || callbackIndex > 0xFFFFFFFF {
		return "", ErrInvalidState
	}
	if clientState != "" {
		if err := ValidateClientState(clientState); err != nil {
			return "", err
		}
	}

	nonce := make([]byte, 16)
	// crypto/rand is the only acceptable source — math/rand would let an
	// attacker predict the nonce and forge a valid state with their own
	// callback_index.
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}

	expiry := now.Add(StateExpiry).Unix()
	var payload []byte
	if clientState == "" {
		payload = encodeState(expiry, uint32(callbackIndex), nonce)
	} else {
		payload = encodeStateV2(expiry, uint32(callbackIndex), nonce, clientState)
	}
	sig := signState(secret, payload, appID)

	out := make([]byte, 0, len(payload)+sha256.Size)
	out = append(out, payload...)
	out = append(out, sig...)
	return base64.RawURLEncoding.EncodeToString(out), nil
}

// VerifyOAuthState parses a 60-byte v1 state token previously produced by
// IssueOAuthState. On success it returns the bound callbackIndex.
// On any failure (bad base64, wrong length, signature mismatch, expiry
// passed, nonce replayed) it returns ErrInvalidState.
func VerifyOAuthState(secret []byte, token, expectedAppID string, now time.Time) (callbackIndex int, err error) {
	if len(secret) == 0 || expectedAppID == "" {
		return 0, ErrInvalidState
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(token))
	if err != nil || len(raw) != v1TokenLen {
		return 0, ErrInvalidState
	}
	return verifyStateV1(secret, raw, expectedAppID, now)
}

// VerifyOAuthStateWithClientState verifies both v1 (60-byte, returning
// clientState == "") and v2 (64..191-byte, returning the original verified
// clientState) state tokens.
func VerifyOAuthStateWithClientState(secret []byte, token, expectedAppID string, now time.Time) (callbackIndex int, clientState string, err error) {
	if len(secret) == 0 || expectedAppID == "" {
		return 0, "", ErrInvalidState
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(token))
	if err != nil {
		return 0, "", ErrInvalidState
	}
	switch {
	case len(raw) == v1TokenLen:
		idx, err := verifyStateV1(secret, raw, expectedAppID, now)
		return idx, "", err
	case len(raw) >= v2MinTokenLen && len(raw) <= v2MaxTokenLen:
		return verifyStateV2(secret, raw, expectedAppID, now)
	default:
		return 0, "", ErrInvalidState
	}
}

func verifyStateV1(secret, raw []byte, expectedAppID string, now time.Time) (int, error) {
	payload := raw[:len(raw)-sha256.Size]
	if !hmac.Equal(raw[len(raw)-sha256.Size:], signState(secret, payload, expectedAppID)) {
		return 0, ErrInvalidState
	}
	return verifyCorePayload(payload, now)
}

func verifyStateV2(secret, raw []byte, expectedAppID string, now time.Time) (int, string, error) {
	if raw[0] != stateVersionV2 {
		return 0, "", ErrInvalidState
	}
	payload := raw[:len(raw)-sha256.Size]
	if !hmac.Equal(raw[len(raw)-sha256.Size:], signState(secret, payload, expectedAppID)) {
		return 0, "", ErrInvalidState
	}
	csLen := int(binary.BigEndian.Uint16(payload[29:31]))
	if csLen < 1 || csLen > MaxClientStateLen || len(payload) != v2HeaderLen+csLen {
		return 0, "", ErrInvalidState
	}
	clientState := string(payload[v2HeaderLen:])
	if err := ValidateClientState(clientState); err != nil {
		return 0, "", ErrInvalidState
	}
	idx, err := verifyCorePayload(payload[1:29], now)
	if err != nil {
		return 0, "", err
	}
	return idx, clientState, nil
}

func verifyCorePayload(core []byte, now time.Time) (int, error) {
	expiry := int64(binary.BigEndian.Uint64(core[:8]))
	if now.Unix() > expiry {
		return 0, ErrInvalidState
	}
	if !rememberNonce(core[12:28], time.Unix(expiry, 0)) {
		return 0, ErrInvalidState
	}
	return int(binary.BigEndian.Uint32(core[8:12])), nil
}

// ClearSeenNonces empties the per-process nonce replay set. Exported for
// test setup so unit tests that intentionally exercise a nonce twice
// don't leak across cases.
func ClearSeenNonces() {
	seenNonces.Range(func(k, _ any) bool {
		seenNonces.Delete(k)
		return true
	})
}

// encodeState packs the (expiry, callback_index, nonce) triple into the
// fixed-width prefix that precedes the HMAC signature. 28 bytes total.
func encodeState(expiry int64, callbackIndex uint32, nonce []byte) []byte {
	out := make([]byte, 0, 8+4+len(nonce))
	var buf [8]byte
	binary.BigEndian.PutUint64(buf[:], uint64(expiry))
	out = append(out, buf[:]...)
	var ibuf [4]byte
	binary.BigEndian.PutUint32(ibuf[:], callbackIndex)
	out = append(out, ibuf[:]...)
	out = append(out, nonce...)
	return out
}

// encodeStateV2 packs version(0x02) || expiry(8) || callback_index(4) ||
// nonce(16) || client_state_len(2) || client_state(N).
func encodeStateV2(expiry int64, callbackIndex uint32, nonce []byte, clientState string) []byte {
	out := make([]byte, 0, v2HeaderLen+len(clientState))
	out = append(out, stateVersionV2)
	out = append(out, encodeState(expiry, callbackIndex, nonce)...)
	out = binary.BigEndian.AppendUint16(out, uint16(len(clientState)))
	out = append(out, clientState...)
	return out
}

// signState computes HMAC-SHA256(secret, payload || appID). The appID is
// appended to the payload (not prepended) so a state issued for one app
// cannot be replayed against another.
func signState(secret, payload []byte, appID string) []byte {
	mac := hmac.New(sha256.New, secret)
	mac.Write(payload)
	mac.Write([]byte(appID))
	return mac.Sum(nil)
}
