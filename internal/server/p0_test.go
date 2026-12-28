package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"simgate/internal/audioframe"
)

func doJSONFrom(t *testing.T, h http.Handler, remoteIP, method, path, token string, body any) (int, map[string]any) {
	t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req := httptest.NewRequest(method, path, rd)
	req.RemoteAddr = remoteIP + ":45678"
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

func TestPairFileStoresOnlyHash(t *testing.T) {
	dir := t.TempDir()
	path := dir + "/pair.json"
	pc, err := WritePairFile(path, 60*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if len(pc.Code) != 6 || pc.CodeHash == "" {
		t.Fatalf("unexpected PairCode: %+v", pc)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), pc.Code) {
		t.Fatalf("pair file leaks the plaintext code: %s", raw)
	}
	if !strings.Contains(string(raw), `"code_hash"`) {
		t.Fatalf("pair file missing code_hash: %s", raw)
	}
}

func TestPairRateLimitPerIP(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)

	// 5 wrong attempts from one IP are allowed; the 6th is rate limited.
	for i := 0; i < 5; i++ {
		if code, _ := doJSONFrom(t, h, "192.168.1.10", "POST", "/api/v1/pair", "", map[string]string{"code": "000000", "name": "t"}); code != 403 {
			t.Fatalf("attempt %d: got %d, want 403", i+1, code)
		}
	}
	if code, _ := doJSONFrom(t, h, "192.168.1.10", "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"}); code != 429 {
		t.Fatalf("6th attempt: got %d, want 429", code)
	}
	// Another IP still has its own budget.
	if code, _ := doJSONFrom(t, h, "192.168.1.11", "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"}); code != 200 {
		t.Fatalf("other ip: got %d, want 200", code)
	}
}

func TestPairLockAfterTenFailures(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	now := time.Now()
	srv.pairLim.now = func() time.Time { return now }
	pc, _ := WritePairFile(pairFile, 60*time.Second)

	// 5 wrong now, wait out the minute window, 5 more -> IP locked for 5 min.
	for i := 0; i < 5; i++ {
		if code, _ := doJSONFrom(t, h, "10.0.0.9", "POST", "/api/v1/pair", "", map[string]string{"code": "111111"}); code != 403 {
			t.Fatalf("round1 attempt %d: %d", i, code)
		}
	}
	now = now.Add(61 * time.Second)
	for i := 0; i < 5; i++ {
		if code, _ := doJSONFrom(t, h, "10.0.0.9", "POST", "/api/v1/pair", "", map[string]string{"code": "222222"}); code != 403 {
			t.Fatalf("round2 attempt %d: %d", i, code)
		}
	}
	// Even the right code is refused while locked.
	if code, _ := doJSONFrom(t, h, "10.0.0.9", "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code}); code != 429 {
		t.Fatalf("locked: got %d, want 429", code)
	}
	// After the lock expires the correct code works again.
	now = now.Add(301 * time.Second)
	if code, _ := doJSONFrom(t, h, "10.0.0.9", "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code}); code != 200 {
		t.Fatalf("after lock: got %d, want 200", code)
	}
}

func TestPairXFForOnlyFromLoopback(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	WritePairFile(pairFile, 60*time.Second)

	req := httptest.NewRequest("POST", "/api/v1/pair", strings.NewReader(`{"code":"000000"}`))
	req.RemoteAddr = "127.0.0.1:5555"
	req.Header.Set("X-Forwarded-For", "203.0.113.7, 127.0.0.1")
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 403 {
		t.Fatalf("got %d", rec.Code)
	}
	// The attempt was accounted to the XFF address, not to loopback.
	srv.pairLim.mu.Lock()
	_, toXFF := srv.pairLim.attempts["203.0.113.7"]
	_, toLoop := srv.pairLim.attempts["127.0.0.1"]
	srv.pairLim.mu.Unlock()
	if !toXFF || toLoop {
		t.Fatalf("XFF accounting wrong: xff=%v loop=%v", toXFF, toLoop)
	}

	// A non-loopback peer cannot spoof X-Forwarded-For.
	req2 := httptest.NewRequest("POST", "/api/v1/pair", strings.NewReader(`{"code":"000000"}`))
	req2.RemoteAddr = "192.168.1.50:5555"
	req2.Header.Set("X-Forwarded-For", "203.0.113.99")
	req2.Header.Set("Content-Type", "application/json")
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, req2)
	srv.pairLim.mu.Lock()
	_, toSpoof := srv.pairLim.attempts["203.0.113.99"]
	_, toReal := srv.pairLim.attempts["192.168.1.50"]
	srv.pairLim.mu.Unlock()
	if toSpoof || !toReal {
		t.Fatalf("XFF spoof accepted: spoof=%v real=%v", toSpoof, toReal)
	}
}

func TestAudioV2EncryptedRoundTrip(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()
	pc, _ := WritePairFile(pairFile, 60*time.Second)
	_, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "t"})
	token := out["token"].(string)

	// info advertises audio_enc.
	if rec := httptest.NewRecorder(); func() bool {
		req := httptest.NewRequest("GET", "/api/v1/info", nil)
		h.ServeHTTP(rec, req)
		return strings.Contains(rec.Body.String(), `"audio_enc":true`)
	}() != true {
		t.Fatalf("info lacks audio_enc: %s", rec.Body.String())
	}

	_, out = doJSON(t, h, "POST", "/api/v1/call/dial", token, map[string]string{"number": "10010"})
	callID := out["call"].(map[string]any)["id"].(string)

	ts := httptest.NewServer(h)
	defer ts.Close()
	client := &http.Client{Transport: &http.Transport{}}

	tokHash := sha256Hex(token)
	keyIn := audioframe.DeriveKey(tokHash, srv.DeviceID(), "in")
	keyOut := audioframe.DeriveKey(tokHash, srv.DeviceID(), "out")

	// --- uplink: valid sealed frame accepted
	var frames [][]byte
	w := audioframe.NewWriter(keyIn, func(f []byte) error {
		frames = append(frames, append([]byte(nil), f...))
		return nil
	})
	if err := w.WritePCM(bytes.Repeat([]byte{0x11, 0x22}, 300), 1); err != nil {
		t.Fatal(err)
	}
	post := func(body []byte) int {
		req, _ := http.NewRequest("POST", ts.URL+"/api/v1/audio/in?call="+callID+"&enc=v2", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		return resp.StatusCode
	}
	if code := post(frames[0]); code != 200 {
		t.Fatalf("v2 uplink: got %d, want 200", code)
	}

	// --- uplink: tampered frame rejected
	bad := append([]byte(nil), frames[0]...)
	bad[len(bad)-1] ^= 0x01
	if code := post(bad); code != 400 {
		t.Fatalf("tampered uplink: got %d, want 400", code)
	}
	// --- uplink: plaintext bytes without enc are rejected when claiming v2
	if code := post([]byte{1, 2, 3, 4}); code != 400 {
		t.Fatalf("plain body under enc=v2: got %d, want 400", code)
	}

	// --- downlink: decrypt at least a few frames
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", ts.URL+"/api/v1/audio/out?call="+callID+"&enc=v2", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("downlink status %d: %s", resp.StatusCode, b)
	}
	if resp.Header.Get("X-SIMGate-Audio") != audioframe.Version {
		t.Fatalf("missing audio version header: %v", resp.Header)
	}
	rd := audioframe.NewReader(keyOut)
	var got []audioframe.ParsedFrame
	buf := make([]byte, 4096)
	for len(got) < 4 {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			fs, derr := rd.Feed(buf[:n])
			if derr != nil {
				t.Fatalf("downlink decrypt: %v", derr)
			}
			got = append(got, fs...)
		}
		if rerr != nil {
			break
		}
	}
	cancel()
	if len(got) < 4 {
		t.Fatalf("got %d downlink frames, want >=4", len(got))
	}
	for i, f := range got {
		if f.Seq != uint32(i+1) {
			t.Fatalf("frame %d seq = %d", i, f.Seq)
		}
		if len(f.Payload) == 0 || len(f.Payload)%2 != 0 {
			t.Fatalf("frame %d payload len = %d", i, len(f.Payload))
		}
	}

	// Wrong key cannot decrypt the captured frame.
	badKey := audioframe.DeriveKey(sha256Hex("not-the-token"), srv.DeviceID(), "out")
	if _, err := audioframe.Open(badKey, func() []byte {
		var tmp [][]byte
		w2 := audioframe.NewWriter(keyOut, func(f []byte) error { tmp = append(tmp, append([]byte(nil), f...)); return nil })
		_ = w2.WritePCM([]byte{1, 2, 3, 4}, 0)
		return tmp[0]
	}()); err == nil {
		t.Fatal("wrong key should not decrypt outbound frame")
	}

	// --- diag exposes audio frame counters
	_, diag := doJSON(t, h, "GET", "/api/v1/diag", token, nil)
	arr, ok := diag["audio"].([]any)
	if !ok || len(arr) == 0 {
		t.Fatalf("diag.audio missing: %v", diag["audio"])
	}
	st := arr[0].(map[string]any)
	if st["enc"] != true || st["out_frames"].(float64) < 4 || st["in_frames"].(float64) < 1 || st["dropped"].(float64) < 2 {
		t.Fatalf("diag.audio stat = %v", st)
	}
}
