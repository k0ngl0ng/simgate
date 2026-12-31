package server

import (
	"testing"
	"time"
)

func TestPairInstanceReplacesOldClient(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pair := func(instance string) (token, id string) {
		t.Helper()
		pc, _ := WritePairFile(pairFile, 60*time.Second)
		code, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "iPhone", "instance": instance})
		if code != 200 {
			t.Fatalf("pair: %d %v", code, out)
		}
		return out["token"].(string), out["client"].(map[string]any)["id"].(string)
	}

	tok1, id1 := pair("inst-aaaa-bbbb")
	tok2, id2 := pair("inst-aaaa-bbbb")
	if id1 == id2 {
		t.Fatalf("re-pair should mint a new client id, got %s twice", id1)
	}

	// The replaced client's token must stop working immediately.
	if code, _ := doJSON(t, h, "GET", "/api/v1/status", tok1, nil); code != 401 {
		t.Fatalf("old token: want 401, got %d", code)
	}

	code, out := doJSON(t, h, "GET", "/api/v1/clients", tok2, nil)
	if code != 200 {
		t.Fatalf("clients: %d", code)
	}
	n := 0
	for _, c := range out["clients"].([]any) {
		m := c.(map[string]any)
		if m["instance"] == "inst-aaaa-bbbb" {
			n++
			if m["id"] != id2 {
				t.Fatalf("stale client %v still listed", m["id"])
			}
		}
	}
	if n != 1 || len(out["clients"].([]any)) != 1 {
		t.Fatalf("want exactly the new client, got %d instance / %d total", n, len(out["clients"].([]any)))
	}

	// A different install (different instance) coexists.
	tok3, _ := pair("inst-cccc-dddd")
	_, out = doJSON(t, h, "GET", "/api/v1/clients", tok3, nil)
	if got := len(out["clients"].([]any)); got != 2 {
		t.Fatalf("want 2 clients, got %d", got)
	}

	// Empty instance keeps the legacy append behaviour.
	pair("")
	_, out = doJSON(t, h, "GET", "/api/v1/clients", tok3, nil)
	if got := len(out["clients"].([]any)); got != 3 {
		t.Fatalf("want 3 clients after legacy pair, got %d", got)
	}

	// Junk instances are ignored (treated as legacy), not stored.
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	code, out = doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "x", "instance": "bad instance!"})
	if code != 200 {
		t.Fatalf("junk instance pair: %d %v", code, out)
	}
	if got, ok := out["client"].(map[string]any)["instance"]; ok && got != "" {
		t.Fatalf("junk instance stored: %v", got)
	}
}
