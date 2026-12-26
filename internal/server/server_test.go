package server

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"simgate/internal/modem"
)

func newTestServer(t *testing.T) (*Server, string) {
	t.Helper()
	dir := t.TempDir()
	pairFile := filepath.Join(dir, "pair.json")
	srv, err := New(Config{
		Listen:     "127.0.0.1:0",
		StateDir:   filepath.Join(dir, "state"),
		PairFile:   pairFile,
		DeviceName: "Test Device",
		Version:    "test",
	}, modem.NewMock())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = srv.Shutdown(t.Context()) })
	return srv, pairFile
}

func doJSON(t *testing.T, h http.Handler, method, path, token string, body any) (int, map[string]any) {
	t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req := httptest.NewRequest(method, path, rd)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var out map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

func TestPairAndAPI(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()

	// info works without auth
	req := httptest.NewRequest("GET", "/api/v1/info", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), `"paired":false`) ||
		!strings.Contains(rec.Body.String(), `"audio":true`) {
		t.Fatalf("info: %d %s", rec.Code, rec.Body.String())
	}

	// protected endpoint without token
	if code, _ := doJSON(t, h, "GET", "/api/v1/status", "", nil); code != 401 {
		t.Fatalf("want 401, got %d", code)
	}

	// pairing without an open window
	if code, _ := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": "123456"}); code != 403 {
		t.Fatalf("want 403 without window, got %d", code)
	}

	// open window + wrong code
	pc, err := WritePairFile(pairFile, 60*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if code, _ := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": "000000", "name": "x"}); code != 403 {
		t.Fatalf("want 403 for wrong code, got %d", code)
	}

	// right code
	code, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "iPhone"})
	if code != 200 {
		t.Fatalf("pair: %d %v", code, out)
	}
	token, _ := out["token"].(string)
	if len(token) != 64 {
		t.Fatalf("token length = %d", len(token))
	}
	// one-shot code: reusing it must fail
	if code, _ := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code}); code != 403 {
		t.Fatalf("pair code reuse: got %d", code)
	}

	// status
	code, out = doJSON(t, h, "GET", "/api/v1/status", token, nil)
	if code != 200 {
		t.Fatalf("status: %d %v", code, out)
	}
	mod, _ := out["modem"].(map[string]any)
	if mod["backend"] != "mock" || mod["registered"] != true {
		t.Fatalf("modem = %v", mod)
	}

	// send + list SMS
	code, out = doJSON(t, h, "POST", "/api/v1/sms", token, map[string]string{"to": "10086", "text": "hello"})
	if code != 200 {
		t.Fatalf("send sms: %d %v", code, out)
	}
	code, out = doJSON(t, h, "GET", "/api/v1/sms", token, nil)
	if code != 200 {
		t.Fatalf("list sms: %d", code)
	}
	arr, _ := out["sms"].([]any)
	if len(arr) < 3 {
		t.Fatalf("sms list len=%d", len(arr))
	}

	// dial → calls → hangup
	code, out = doJSON(t, h, "POST", "/api/v1/call/dial", token, map[string]string{"number": "10010"})
	if code != 200 {
		t.Fatalf("dial: %d %v", code, out)
	}
	call, _ := out["call"].(map[string]any)
	id, _ := call["id"].(string)
	code, out = doJSON(t, h, "GET", "/api/v1/calls", token, nil)
	if code != 200 {
		t.Fatalf("calls: %d", code)
	}
	if len(out["calls"].([]any)) != 1 {
		t.Fatalf("calls = %v", out["calls"])
	}
	if code, _ := doJSON(t, h, "POST", "/api/v1/call/hangup", token, map[string]string{"id": id}); code != 200 {
		t.Fatalf("hangup: %d", code)
	}
	code, out = doJSON(t, h, "GET", "/api/v1/calls", token, nil)
	if code != 200 || len(out["calls"].([]any)) != 0 {
		t.Fatalf("after hangup calls=%v code=%d", out["calls"], code)
	}

	// remove client
	code, out = doJSON(t, h, "GET", "/api/v1/clients", token, nil)
	if code != 200 || len(out["clients"].([]any)) != 1 {
		t.Fatalf("clients: %d %v", code, out)
	}
	cid := out["clients"].([]any)[0].(map[string]any)["id"].(string)
	if code, _ := doJSON(t, h, "DELETE", "/api/v1/clients/"+cid, token, nil); code != 200 {
		t.Fatalf("delete client: %d", code)
	}
	if code, _ := doJSON(t, h, "GET", "/api/v1/status", token, nil); code != 401 {
		t.Fatalf("token should be invalid after removal, got %d", code)
	}
}

func TestStatePersists(t *testing.T) {
	dir := t.TempDir()
	cfg := Config{
		Listen:     "127.0.0.1:0",
		StateDir:   dir,
		PairFile:   filepath.Join(dir, "pair.json"),
		DeviceName: "Persisted",
		Version:    "test",
	}
	s1, err := New(cfg, modem.NewMock())
	if err != nil {
		t.Fatal(err)
	}
	id1 := s1.DeviceID()
	// pair once
	pc, _ := WritePairFile(cfg.PairFile, 60*time.Second)
	code, out := doJSON(t, s1.Handler(), "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "a"})
	if code != 200 {
		t.Fatalf("pair: %d", code)
	}
	s2, err := New(cfg, modem.NewMock())
	if err != nil {
		t.Fatal(err)
	}
	if s2.DeviceID() != id1 {
		t.Fatalf("device id changed: %s -> %s", id1, s2.DeviceID())
	}
	if !s2.HasClients() {
		t.Fatal("clients were not persisted")
	}
	token := out["token"].(string)
	if code, _ := doJSON(t, s2.Handler(), "GET", "/api/v1/status", token, nil); code != 200 {
		t.Fatalf("token not valid after restart: %d", code)
	}
}
