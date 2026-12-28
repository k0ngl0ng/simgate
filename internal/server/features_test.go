package server

import (
	"context"

	"testing"
	"time"
)

func TestSMSDelete(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	code, out := doJSON(t, h, "GET", "/api/v1/sms", token, nil)
	if code != 200 {
		t.Fatalf("list: %d", code)
	}
	first := out["sms"].([]any)[0].(map[string]any)
	id := first["id"].(string)

	if code, out := doJSON(t, h, "DELETE", "/api/v1/sms/"+id, token, nil); code != 200 {
		t.Fatalf("delete: %d %v", code, out)
	}
	_, out = doJSON(t, h, "GET", "/api/v1/sms", token, nil)
	for _, m := range out["sms"].([]any) {
		if m.(map[string]any)["id"] == id {
			t.Fatalf("sms %s still listed after delete", id)
		}
	}
	if code, _ := doJSON(t, h, "DELETE", "/api/v1/sms/"+id, token, nil); code != 404 {
		t.Fatalf("second delete: want 404, got %d", code)
	}
}

func TestHoldResume(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	code, out := doJSON(t, h, "POST", "/api/v1/call/dial", token, map[string]string{"number": "10010"})
	if code != 200 {
		t.Fatalf("dial: %d %v", code, out)
	}
	id := out["call"].(map[string]any)["id"].(string)
	// mock promotes dialing → active after 1.5 s
	deadline := time.Now().Add(4 * time.Second)
	active := false
	for time.Now().Before(deadline) {
		_, out = doJSON(t, h, "GET", "/api/v1/calls", token, nil)
		for _, c := range out["calls"].([]any) {
			cm := c.(map[string]any)
			if cm["id"] == id && cm["state"] == "active" {
				active = true
			}
		}
		if active {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !active {
		t.Fatal("mock call never became active")
	}

	if code, out := doJSON(t, h, "POST", "/api/v1/call/hold", token, map[string]string{"id": id}); code != 200 {
		t.Fatalf("hold: %d %v", code, out)
	}
	_, out = doJSON(t, h, "GET", "/api/v1/calls", token, nil)
	if st := out["calls"].([]any)[0].(map[string]any)["state"]; st != "held" {
		t.Fatalf("state after hold = %v", st)
	}
	if code, out := doJSON(t, h, "POST", "/api/v1/call/resume", token, map[string]string{"id": id}); code != 200 {
		t.Fatalf("resume: %d %v", code, out)
	}
	_, out = doJSON(t, h, "GET", "/api/v1/calls", token, nil)
	if st := out["calls"].([]any)[0].(map[string]any)["state"]; st != "active" {
		t.Fatalf("state after resume = %v", st)
	}
	// resuming an active call is a conflict, not a crash
	if code, _ := doJSON(t, h, "POST", "/api/v1/call/resume", token, map[string]string{"id": id}); code != 409 {
		t.Fatalf("resume active: want 409, got %d", code)
	}
}

func TestRegionEndpoint(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	code, out := doJSON(t, h, "GET", "/api/v1/region?number=%2B8613800138000", token, nil)
	if code != 200 {
		t.Fatalf("region: %d %v", code, out)
	}
	if r, _ := out["region"].(string); r != "北京市" {
		t.Fatalf("region = %q", r)
	}
}

func TestIsUnconfirmed(t *testing.T) {
	if !isUnconfirmed(context.DeadlineExceeded) {
		t.Fatal("DeadlineExceeded should be unconfirmed")
	}
	if isUnconfirmed(context.Canceled) {
		t.Fatal("Canceled is not an unconfirmed result")
	}
	if !isUnconfirmed(errString("mmcli: command timeout")) {
		t.Fatal("timeout text should be unconfirmed")
	}
	if isUnconfirmed(errString("modem refused")) {
		t.Fatal("plain error is not unconfirmed")
	}
}

type errString string

func (e errString) Error() string { return string(e) }
