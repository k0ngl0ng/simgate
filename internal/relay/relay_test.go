package relay

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func freeAddr(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func TestRelayProxy(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Backend", "yes")
		fmt.Fprintf(w, "hello path=%s q=%s method=%s", r.URL.Path, r.URL.RawQuery, r.Method)
	}))
	defer backend.Close()
	localAPI := strings.TrimPrefix(backend.URL, "http://")

	ctl := freeAddr(t)
	httpAddr := freeAddr(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cert, key, fp, cerr := EnsureCert(t.TempDir())
	if cerr != nil {
		t.Fatal(cerr)
	}
	srv := NewServer(ServerConfig{ControlAddr: ctl, HTTPAddr: httpAddr, ControlCert: cert, ControlKey: key, Devices: map[string]string{"dev1": "sec"}})
	go func() { _ = srv.Run(ctx) }()

	cl := &Client{Addr: ctl, ID: "dev1", Secret: "sec", LocalAPI: localAPI, Pin: fp}
	go cl.Run(ctx)

	url := "http://" + httpAddr + "/d/dev1/hello?x=1"
	var (
		resp *http.Response
		err  error
	)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		resp, err = http.Get(url)
		if err == nil && resp.StatusCode == http.StatusOK {
			break
		}
		if resp != nil {
			_ = resp.Body.Close()
		}
		time.Sleep(40 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("relay request: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	want := "hello path=/hello q=x=1 method=GET"
	if string(body) != want {
		t.Fatalf("body = %q, want %q", body, want)
	}
	if resp.Header.Get("X-Backend") != "yes" {
		t.Fatalf("header lost: %v", resp.Header)
	}

	// Unknown device is reported offline.
	r2, err := http.Get("http://" + httpAddr + "/d/ghost/x")
	if err != nil {
		t.Fatal(err)
	}
	_ = r2.Body.Close()
	if r2.StatusCode != http.StatusBadGateway {
		t.Fatalf("ghost device status = %d", r2.StatusCode)
	}

	// /d/<id> without trailing slash redirects so relative PWA URLs resolve.
	noRedir := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	r3, err := noRedir.Get("http://" + httpAddr + "/d/dev1?x=1")
	if err != nil {
		t.Fatal(err)
	}
	_ = r3.Body.Close()
	if r3.StatusCode != http.StatusMovedPermanently || r3.Header.Get("Location") != "/d/dev1/?x=1" {
		t.Fatalf("redirect: %d location=%q", r3.StatusCode, r3.Header.Get("Location"))
	}
}

func TestRelayRejectsBadSecret(t *testing.T) {
	ctl := freeAddr(t)
	httpAddr := freeAddr(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	cert, key, fp, cerr := EnsureCert(t.TempDir())
	if cerr != nil {
		t.Fatal(cerr)
	}
	srv := NewServer(ServerConfig{ControlAddr: ctl, HTTPAddr: httpAddr, ControlCert: cert, ControlKey: key, Devices: map[string]string{"dev1": "right"}})
	go func() { _ = srv.Run(ctx) }()

	cl := &Client{Addr: ctl, ID: "dev1", Secret: "wrong", LocalAPI: "127.0.0.1:1", Pin: fp}
	go cl.Run(ctx)

	time.Sleep(300 * time.Millisecond)
	r, err := http.Get("http://" + httpAddr + "/d/dev1/x")
	if err != nil {
		t.Fatal(err)
	}
	_ = r.Body.Close()
	if r.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 502 for rejected device, got %d", r.StatusCode)
	}
}

func TestRelayPinMismatchRejected(t *testing.T) {
	ctl := freeAddr(t)
	httpAddr := freeAddr(t)
	cert, key, _, err := EnsureCert(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	_, _, otherFP, err := EnsureCert(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	srv := NewServer(ServerConfig{ControlAddr: ctl, HTTPAddr: httpAddr, ControlCert: cert, ControlKey: key, Devices: map[string]string{"dev1": "right"}})
	go func() { _ = srv.Run(ctx) }()

	// Device configured with a different fingerprint: TLS handshake must fail.
	cl := &Client{Addr: ctl, ID: "dev1", Secret: "right", LocalAPI: "127.0.0.1:1", Pin: otherFP}
	go cl.Run(ctx)

	// Legacy plaintext client speaking to a TLS relay must not get through.
	plain := &Client{Addr: ctl, ID: "dev1", Secret: "right", LocalAPI: "127.0.0.1:1"}
	go plain.Run(ctx)

	time.Sleep(500 * time.Millisecond)
	r, err := http.Get("http://" + httpAddr + "/d/dev1/x")
	if err != nil {
		t.Fatal(err)
	}
	_ = r.Body.Close()
	if r.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 502 with mismatched pin / plaintext client, got %d", r.StatusCode)
	}
}

func TestRelayLegacyPlaintextStillWorks(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "legacy-ok")
	}))
	defer backend.Close()
	localAPI := strings.TrimPrefix(backend.URL, "http://")
	ctl := freeAddr(t)
	httpAddr := freeAddr(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	srv := NewServer(ServerConfig{ControlAddr: ctl, HTTPAddr: httpAddr, Devices: map[string]string{"dev1": "sec"}})
	go func() { _ = srv.Run(ctx) }()
	cl := &Client{Addr: ctl, ID: "dev1", Secret: "sec", LocalAPI: localAPI}
	go cl.Run(ctx)

	deadline := time.Now().Add(4 * time.Second)
	var body string
	for time.Now().Before(deadline) {
		r, err := http.Get("http://" + httpAddr + "/d/dev1/")
		if err == nil && r.StatusCode == http.StatusOK {
			b, _ := io.ReadAll(r.Body)
			_ = r.Body.Close()
			body = string(b)
			break
		}
		if r != nil {
			_ = r.Body.Close()
		}
		time.Sleep(50 * time.Millisecond)
	}
	if body != "legacy-ok" {
		t.Fatalf("legacy relay body = %q", body)
	}
}
