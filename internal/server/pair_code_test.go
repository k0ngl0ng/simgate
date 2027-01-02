package server

import (
	"strings"
	"testing"
	"time"
)

func TestPairCodeEndpoint(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()

	// Unpaired clients cannot mint codes.
	if code, _ := doJSON(t, h, "POST", "/api/v1/pair/code", "", map[string]any{"ttl_seconds": 300}); code != 401 {
		t.Fatalf("unauthenticated pair/code: want 401, got %d", code)
	}

	// Pair a first client to obtain a token.
	pc, err := WritePairFile(pairFile, 60*time.Second)
	if err != nil {
		t.Fatalf("WritePairFile: %v", err)
	}
	code, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "admin"})
	if code != 200 {
		t.Fatalf("pair: %d %v", code, out)
	}
	token := out["token"].(string)

	// Authenticated client can mint a fresh pairing code.
	code, out = doJSON(t, h, "POST", "/api/v1/pair/code", token, map[string]any{"ttl_seconds": 300})
	if code != 200 {
		t.Fatalf("pair/code: %d %v", code, out)
	}
	minted, _ := out["code"].(string)
	if len(minted) != 6 || strings.Trim(minted, "0123456789") != "" {
		t.Fatalf("bad code %q", minted)
	}
	if got := int(out["expires_in"].(float64)); got != 300 {
		t.Fatalf("expires_in: want 300, got %d", got)
	}
	exp, _ := out["expires_at"].(float64)
	if d := time.Until(time.Unix(int64(exp), 0)); d < 250*time.Second || d > 310*time.Second {
		t.Fatalf("expires_at off: %v", d)
	}

	// The minted code actually pairs a new client.
	code, out = doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": minted, "name": "iPhone"})
	if code != 200 {
		t.Fatalf("pair with minted code: %d %v", code, out)
	}

	// Default TTL and clamping.
	for _, tc := range []struct {
		body any
		want int
	}{
		{map[string]any{}, 600},
		{map[string]any{"ttl_seconds": 5}, 60},
		{map[string]any{"ttl_seconds": 999999}, 3600},
	} {
		code, out = doJSON(t, h, "POST", "/api/v1/pair/code", token, tc.body)
		if code != 200 {
			t.Fatalf("pair/code %v: %d %v", tc.body, code, out)
		}
		if got := int(out["expires_in"].(float64)); got != tc.want {
			t.Fatalf("pair/code %v: want ttl %d, got %d", tc.body, tc.want, got)
		}
	}

	// A newer code replaces the previous one: the earlier code is rejected.
	_, o1 := doJSON(t, h, "POST", "/api/v1/pair/code", token, map[string]any{"ttl_seconds": 120})
	_, o2 := doJSON(t, h, "POST", "/api/v1/pair/code", token, map[string]any{"ttl_seconds": 120})
	c1 := o1["code"].(string)
	c2 := o2["code"].(string)
	if c1 != c2 {
		if code, _ := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": c1, "name": "old"}); code != 403 {
			t.Fatalf("superseded code: want 403, got %d", code)
		}
	}
	if code, _ := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": c2, "name": "new"}); code != 200 {
		t.Fatalf("latest code rejected: %d", code)
	}
}
