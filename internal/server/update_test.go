package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"simgate/internal/selfupdate"
)

func updateTestKey(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	seed := make([]byte, ed25519.SeedSize)
	for i := range seed {
		seed[i] = byte(200 - i)
	}
	priv := ed25519.NewKeyFromSeed(seed)
	return priv.Public().(ed25519.PublicKey), priv
}

func signedUpdatePkg(t *testing.T, priv ed25519.PrivateKey, version string, binary []byte) []byte {
	t.Helper()
	m := selfupdate.NewManifest(version, "linux", "arm64", "test-key", binary, time.Unix(1767225600, 0))
	if err := selfupdate.SignManifest(&m, priv); err != nil {
		t.Fatalf("SignManifest: %v", err)
	}
	pkg, err := selfupdate.BuildPackage(m, binary)
	if err != nil {
		t.Fatalf("BuildPackage: %v", err)
	}
	return pkg
}

func TestSystemUpdateEndpoint(t *testing.T) {
	srv, pairFile := newTestServer(t)
	h := srv.Handler()

	// Feature is reported as disabled until an updater is configured.
	if code, _ := doJSON(t, h, "POST", "/api/v1/system/update", "", map[string]any{}); code != 401 {
		t.Fatalf("unauthenticated update: want 401, got %d", code)
	}
	pc, err := WritePairFile(pairFile, 60*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	code, out := doJSON(t, h, "POST", "/api/v1/pair", "", map[string]string{"code": pc.Code, "name": "admin"})
	if code != 200 {
		t.Fatalf("pair: %d %v", code, out)
	}
	token := out["token"].(string)

	// Without an updater the endpoint is 404.
	code, out = doJSON(t, h, "POST", "/api/v1/system/update", token, map[string]any{})
	if code != 404 {
		t.Fatalf("update without updater: want 404, got %d %v", code, out)
	}
	// info advertises system_update=false.
	req := httptest.NewRequest("GET", "/api/v1/info", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if !bytes.Contains(rec.Body.Bytes(), []byte(`"system_update":false`)) {
		t.Fatalf("info before SetUpdater: %s", rec.Body.String())
	}

	// Configure an updater working on temp paths.
	root := t.TempDir()
	target := filepath.Join(root, "bin", "simgated")
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, []byte("old simgated 0.9.8"), 0o755); err != nil {
		t.Fatal(err)
	}
	pub, priv := updateTestKey(t)
	upd := selfupdate.New(filepath.Join(root, "update"), target, "0.9.8")
	upd.Keys = map[string]ed25519.PublicKey{"test-key": pub}
	upd.GOOS, upd.GOARCH = "linux", "arm64"
	upd.SkipExecVerify = true
	upd.Logf = t.Logf
	srv.SetUpdater(upd)

	// info now advertises system_update=true.
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/api/v1/info", nil))
	if !bytes.Contains(rec.Body.Bytes(), []byte(`"system_update":true`)) {
		t.Fatalf("info after SetUpdater: %s", rec.Body.String())
	}

	postRaw := func(body []byte) (int, map[string]any) {
		t.Helper()
		req := httptest.NewRequest("POST", "/api/v1/system/update", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/octet-stream")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		var m map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &m)
		return rec.Code, m
	}

	// Garbage body: 400, target untouched.
	if code, m := postRaw([]byte("not a package")); code != 400 {
		t.Fatalf("garbage package: want 400, got %d %v", code, m)
	}
	if b, _ := os.ReadFile(target); string(b) != "old simgated 0.9.8" {
		t.Fatalf("target changed on rejected upload: %q", b)
	}

	// Active call blocks the update (409) without touching anything.
	call, err := srv.modem.Dial(context.Background(), "10086")
	if err != nil {
		t.Fatal(err)
	}
	newBin := []byte("new simgated 0.9.9 binary")
	if code, m := postRaw(signedUpdatePkg(t, priv, "0.9.9", newBin)); code != 409 {
		t.Fatalf("update during call: want 409, got %d %v", code, m)
	}
	if b, _ := os.ReadFile(target); string(b) != "old simgated 0.9.8" {
		t.Fatalf("target changed during call: %q", b)
	}
	if err := srv.modem.Hangup(context.Background(), call.ID); err != nil {
		t.Fatal(err)
	}

	// Same version as the running one is refused.
	if code, m := postRaw(signedUpdatePkg(t, priv, "0.9.8", []byte("rebuild 0.9.8"))); code != 409 {
		t.Fatalf("same version: want 409, got %d %v", code, m)
	}

	// A valid signed package is accepted and staged.
	restarted := make(chan struct{}, 4)
	upd.Restart = func() { restarted <- struct{}{} }
	code, m := postRaw(signedUpdatePkg(t, priv, "0.9.9", newBin))
	if code != 200 {
		t.Fatalf("valid update: %d %v", code, m)
	}
	if m["ok"] != true || m["status"] != "restarting" || m["version"] != "0.9.9" || m["prev_version"] != "0.9.8" {
		t.Fatalf("update response: %v", m)
	}
	if b, _ := os.ReadFile(target); string(b) != string(newBin) {
		t.Fatalf("target not replaced: %q", b)
	}
	pendingBytes, err := os.ReadFile(filepath.Join(root, "update", "pending.json"))
	if err != nil {
		t.Fatalf("pending marker missing: %v", err)
	}
	var p selfupdate.Pending
	if err := json.Unmarshal(pendingBytes, &p); err != nil {
		t.Fatal(err)
	}
	if p.Version != "0.9.9" || p.PrevVersion != "0.9.8" {
		t.Fatalf("pending marker: %+v", p)
	}
	// Restart is scheduled asynchronously (500 ms); wait for it briefly.
	select {
	case <-restarted:
	case <-time.After(2 * time.Second):
		t.Fatal("restart was not scheduled after a successful update")
	}

	// The device-side startup reconciliation sees the marker and puts the
	// new version on trial, then commits once healthy.
	srv.SetUpdater(nil) // stop the handler from racing below
	newUpd := selfupdate.New(filepath.Join(root, "update"), target, "0.9.9")
	newUpd.Keys = map[string]ed25519.PublicKey{"test-key": pub}
	newUpd.GOOS, newUpd.GOARCH = "linux", "arm64"
	newUpd.SkipExecVerify = true
	act, err := newUpd.OnStartup()
	if err != nil || act != selfupdate.StartupTentative {
		t.Fatalf("OnStartup after update: act=%v err=%v", act, err)
	}
	if err := newUpd.Commit(); err != nil {
		t.Fatalf("Commit: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "update", "pending.json")); !os.IsNotExist(err) {
		t.Fatalf("pending marker still present after commit: %v", err)
	}
}
