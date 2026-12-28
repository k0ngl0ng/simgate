package server

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"simgate/internal/modem"
)

// stuckModem wraps the mock modem and lets tests make SendSMS block or fail.
type stuckModem struct {
	modem.Modem
	mu      sync.Mutex
	sends   int
	dials   int
	failErr error
	started chan struct{}
	release chan struct{}
}

func (m *stuckModem) SendSMS(ctx context.Context, to, text string) (modem.SMS, error) {
	m.mu.Lock()
	m.sends++
	fail := m.failErr
	started, release := m.started, m.release
	m.mu.Unlock()
	if started != nil {
		select {
		case started <- struct{}{}:
		default:
		}
	}
	if release != nil {
		<-release
	}
	if fail != nil {
		return modem.SMS{}, fail
	}
	return m.Modem.SendSMS(ctx, to, text)
}

func (m *stuckModem) Dial(ctx context.Context, number string) (modem.Call, error) {
	m.mu.Lock()
	m.dials++
	fail := m.failErr
	m.mu.Unlock()
	if fail != nil {
		return modem.Call{}, fail
	}
	return m.Modem.Dial(ctx, number)
}

func (m *stuckModem) counts() (sends, dials int) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.sends, m.dials
}

func newIdemServer(t *testing.T, m modem.Modem) *Server {
	t.Helper()
	dir := t.TempDir()
	srv, err := New(Config{
		Listen:     "127.0.0.1:0",
		StateDir:   filepath.Join(dir, "state"),
		PairFile:   filepath.Join(dir, "pair.json"),
		DeviceName: "Test Device",
		Version:    "test",
	}, m)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = srv.Shutdown(t.Context()) })
	return srv
}

func pairToken(t *testing.T, srv *Server) string {
	t.Helper()
	pc, err := srv.OpenPairWindow(60 * time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest("POST", "/api/v1/pair", strings.NewReader(`{"code":"`+pc.Code+`","name":"t"}`))
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != 200 {
		t.Fatalf("pair: %d %s", rec.Code, rec.Body.String())
	}
	out := decodeMap(t, rec.Body.Bytes())
	tok, _ := out["token"].(string)
	if tok == "" {
		t.Fatal("pair response has no token")
	}
	return tok
}

func doJSONH(t *testing.T, h http.Handler, method, path, token string, body any) (int, map[string]any, http.Header) {
	t.Helper()
	var rd *strings.Reader
	if body != nil {
		var raw []byte
		switch v := body.(type) {
		case string:
			raw = []byte(v)
		default:
			raw = mustMarshal(t, v)
		}
		rd = strings.NewReader(string(raw))
	} else {
		rd = strings.NewReader("")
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
	return rec.Code, decodeMap(t, rec.Body.Bytes()), rec.Header()
}

func countOutSMS(t *testing.T, h http.Handler, token, peer, text string) int {
	t.Helper()
	code, out, _ := doJSONH(t, h, "GET", "/api/v1/sms", token, nil)
	if code != 200 {
		t.Fatalf("list sms: %d", code)
	}
	n := 0
	for _, it := range out["sms"].([]any) {
		m := it.(map[string]any)
		if m["dir"] == "out" && m["peer"] == peer && m["text"] == text {
			n++
		}
	}
	return n
}

func TestSMSSendIdempotentReplay(t *testing.T) {
	srv := newIdemServer(t, modem.NewMock())
	h := srv.Handler()
	token := pairToken(t, srv)

	body := map[string]any{"to": "10086", "text": "hello once", "request_id": "sms-req-0001"}
	code, out, hdr := doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 200 {
		t.Fatalf("first send: %d %v", code, out)
	}
	id1 := out["sms"].(map[string]any)["id"].(string)
	if hdr.Get("X-SIMGate-Replay") != "" {
		t.Fatal("first send must not be a replay")
	}

	code, out, hdr = doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 200 {
		t.Fatalf("replay: %d %v", code, out)
	}
	id2 := out["sms"].(map[string]any)["id"].(string)
	if id2 != id1 {
		t.Fatalf("replay returned different sms id: %s vs %s", id2, id1)
	}
	if hdr.Get("X-SIMGate-Replay") != "1" {
		t.Fatal("replay missing X-SIMGate-Replay header")
	}
	if n := countOutSMS(t, h, token, "10086", "hello once"); n != 1 {
		t.Fatalf("outbound messages = %d, want 1", n)
	}
}

func TestSMSSendConflictAndValidation(t *testing.T) {
	srv := newIdemServer(t, modem.NewMock())
	h := srv.Handler()
	token := pairToken(t, srv)

	if code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "a", "request_id": "short"}); code != 400 {
		t.Fatalf("invalid request_id: want 400, got %d %v", code, out)
	}
	if code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "first", "request_id": "sms-conflict-01"}); code != 200 {
		t.Fatalf("send: %d %v", code, out)
	}
	code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "second", "request_id": "sms-conflict-01"})
	if code != 409 || out["code"] != "request_id_conflict" {
		t.Fatalf("conflict: want 409 request_id_conflict, got %d %v", code, out)
	}
	if n := countOutSMS(t, h, token, "10086", "second"); n != 0 {
		t.Fatalf("conflicting request must not send, got %d", n)
	}
	if n := countOutSMS(t, h, token, "10086", "first"); n != 1 {
		t.Fatalf("first message count = %d, want 1", n)
	}
}

func TestDialIdempotentReplay(t *testing.T) {
	srv := newIdemServer(t, modem.NewMock())
	h := srv.Handler()
	token := pairToken(t, srv)

	body := map[string]any{"number": "10010", "request_id": "dial-req-0001"}
	code, out, _ := doJSONH(t, h, "POST", "/api/v1/call/dial", token, body)
	if code != 200 {
		t.Fatalf("dial: %d %v", code, out)
	}
	id1 := out["call"].(map[string]any)["id"].(string)

	code, out, hdr := doJSONH(t, h, "POST", "/api/v1/call/dial", token, body)
	if code != 200 || hdr.Get("X-SIMGate-Replay") != "1" {
		t.Fatalf("dial replay: %d hdr=%q %v", code, hdr.Get("X-SIMGate-Replay"), out)
	}
	if id2 := out["call"].(map[string]any)["id"].(string); id2 != id1 {
		t.Fatalf("replay returned different call: %s vs %s", id2, id1)
	}
	_, calls, _ := doJSONH(t, h, "GET", "/api/v1/calls", token, nil)
	if n := len(calls["calls"].([]any)); n != 1 {
		t.Fatalf("active calls = %d, want 1", n)
	}
}

func TestIdempotentUncertainNotResent(t *testing.T) {
	base := modem.NewMock()
	m := &stuckModem{Modem: base, failErr: context.DeadlineExceeded}
	srv := newIdemServer(t, m)
	h := srv.Handler()
	token := pairToken(t, srv)

	body := map[string]any{"to": "10086", "text": "uncertain", "request_id": "sms-uncertain-1"}
	code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 504 || out["code"] != "unconfirmed" {
		t.Fatalf("first: want 504 unconfirmed, got %d %v", code, out)
	}
	code, out, _ = doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 504 || out["code"] != "unconfirmed" {
		t.Fatalf("retry: want 504 unconfirmed, got %d %v", code, out)
	}
	if sends, _ := m.counts(); sends != 1 {
		t.Fatalf("modem SendSMS called %d times, want 1 (retry must not re-send)", sends)
	}

	// Dial behaves the same way.
	code, out, _ = doJSONH(t, h, "POST", "/api/v1/call/dial", token, map[string]any{"number": "10010", "request_id": "dial-uncertain-1"})
	if code != 504 || out["code"] != "unconfirmed" {
		t.Fatalf("dial: want 504 unconfirmed, got %d %v", code, out)
	}
	code, _, _ = doJSONH(t, h, "POST", "/api/v1/call/dial", token, map[string]any{"number": "10010", "request_id": "dial-uncertain-1"})
	if code != 504 {
		t.Fatalf("dial retry: want 504, got %d", code)
	}
	if _, dials := m.counts(); dials != 1 {
		t.Fatalf("modem Dial called %d times, want 1", dials)
	}
}

func TestIdempotentPendingReturns202(t *testing.T) {
	m := &stuckModem{Modem: modem.NewMock(), started: make(chan struct{}, 1), release: make(chan struct{})}
	srv := newIdemServer(t, m)
	h := srv.Handler()
	token := pairToken(t, srv)

	body := map[string]any{"to": "10086", "text": "slow", "request_id": "sms-pending-01"}
	done := make(chan struct{})
	var firstCode int
	var firstOut map[string]any
	go func() {
		defer close(done)
		req := httptest.NewRequest("POST", "/api/v1/sms", strings.NewReader(mustJSONString(t, body)))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		firstCode = rec.Code
		firstOut = decodeMap(t, rec.Body.Bytes())
	}()
	select {
	case <-m.started:
	case <-time.After(3 * time.Second):
		t.Fatal("modem SendSMS never started")
	}

	code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 202 || out["status"] != "pending" {
		t.Fatalf("concurrent retry: want 202 pending, got %d %v", code, out)
	}
	close(m.release)
	<-done
	if firstCode != 200 {
		t.Fatalf("first request: want 200, got %d %v", firstCode, firstOut)
	}
	id1 := firstOut["sms"].(map[string]any)["id"].(string)

	code, out, hdr := doJSONH(t, h, "POST", "/api/v1/sms", token, body)
	if code != 200 || hdr.Get("X-SIMGate-Replay") != "1" {
		t.Fatalf("late replay: %d %v", code, out)
	}
	if id2 := out["sms"].(map[string]any)["id"].(string); id2 != id1 {
		t.Fatalf("late replay id = %s, want %s", id2, id1)
	}
	if sends, _ := m.counts(); sends != 1 {
		t.Fatalf("SendSMS called %d times, want 1", sends)
	}
}

func TestOpStoreReloadPromotesPendingToUncertain(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	st := newOpStore(path)
	if existing, conflict := st.reserve("c1", opKindSMS, "after-restart-1", opPayloadHash(opKindSMS, "10086", "hi")); existing != nil || conflict {
		t.Fatalf("reserve: %v conflict=%v", existing, conflict)
	}
	// A fresh store (process restart) must not see the record as executable.
	st2 := newOpStore(path)
	rec, conflict := st2.reserve("c1", opKindSMS, "after-restart-1", opPayloadHash(opKindSMS, "10086", "hi"))
	if conflict || rec == nil {
		t.Fatalf("reloaded reserve: rec=%v conflict=%v", rec, conflict)
	}
	if rec.Status != opUncertain {
		t.Fatalf("reloaded status = %q, want uncertain", rec.Status)
	}
}

func TestSMSSendWithoutRequestIDIsLegacy(t *testing.T) {
	srv := newIdemServer(t, modem.NewMock())
	h := srv.Handler()
	token := pairToken(t, srv)
	for i := 0; i < 2; i++ {
		if code, out, _ := doJSONH(t, h, "POST", "/api/v1/sms", token, map[string]any{"to": "10086", "text": "legacy"}); code != 200 {
			t.Fatalf("legacy send %d: %d %v", i, code, out)
		}
	}
	if n := countOutSMS(t, h, token, "10086", "legacy"); n != 2 {
		t.Fatalf("legacy outbound count = %d, want 2", n)
	}
}

func decodeMap(t *testing.T, b []byte) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatalf("decode json: %v (%s)", err, string(b))
	}
	return out
}

func mustMarshal(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func mustJSONString(t *testing.T, v any) string {
	t.Helper()
	return string(mustMarshal(t, v))
}
