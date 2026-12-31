package server

import (
	"testing"
	"time"
)

func TestSIMInfoAndBatteryEndpoints(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	code, out := doJSON(t, h, "GET", "/api/v1/sim", token, nil)
	if code != 200 {
		t.Fatalf("sim: %d %v", code, out)
	}
	sim := out["sim"].(map[string]any)
	if sim["active"].(float64) != 0 || sim["dual_sim"].(bool) {
		t.Fatalf("sim = %v", sim)
	}
	if slots := sim["slots"].([]any); len(slots) != 1 || !slots[0].(map[string]any)["present"].(bool) {
		t.Fatalf("slots = %v", sim["slots"])
	}

	code, out = doJSON(t, h, "GET", "/api/v1/battery", token, nil)
	if code != 200 || out["battery"] == nil {
		t.Fatalf("battery: %d %v", code, out)
	}
	code, out = doJSON(t, h, "GET", "/api/v1/status", token, nil)
	if code != 200 || out["battery"] == nil {
		t.Fatalf("status battery: %d %v", code, out)
	}

	_, out = doJSON(t, h, "GET", "/api/v1/info", "", nil)
	feats := out["features"].(map[string]any)
	if feats["sms_card"] != true || feats["battery"] != true {
		t.Fatalf("features = %v", feats)
	}
}

func TestSMSSendCard(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	code, out := doJSON(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "hi", "card": 1})
	if code != 200 {
		t.Fatalf("send card1: %d %v", code, out)
	}
	sms := out["sms"].(map[string]any)
	if int(sms["card"].(float64)) != 1 || sms["sim"] != "SIM2" {
		t.Fatalf("sms = %v", sms)
	}

	if code, _ := doJSON(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "hi", "card": 2}); code != 400 {
		t.Fatalf("bad card: want 400, got %d", code)
	}

	// Same request_id with a different card is a different payload.
	body := map[string]any{"to": "10086", "text": "same", "request_id": "card-hash-0001", "card": 0}
	if code, out := doJSON(t, h, "POST", "/api/v1/sms", token, body); code != 200 {
		t.Fatalf("first send: %d %v", code, out)
	}
	body["card"] = 1
	if code, _ := doJSON(t, h, "POST", "/api/v1/sms", token, body); code != 409 {
		t.Fatalf("different card same request_id: want 409, got %d", code)
	}
	// Replay of the identical body still returns the original result.
	body["card"] = 0
	if code, out := doJSON(t, h, "POST", "/api/v1/sms", token, body); code != 200 {
		t.Fatalf("replay: %d %v", code, out)
	}
}
