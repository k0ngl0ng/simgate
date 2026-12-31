package server

import (
	"bufio"
	"crypto/tls"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"simgate/internal/modem"
)

// startTestHTTPS binds an ephemeral port and serves the server's HTTPS stack
// (including the plaintext redirect wrapper) on it.
func startTestHTTPS(t *testing.T, srv *Server) (addr string) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	wrapped := newPlainRedirectListener(ln, srv.diagf)
	go func() { _ = srv.httpsSv.ServeTLS(wrapped, "", "") }()
	t.Cleanup(func() { _ = srv.httpsSv.Close() })
	return ln.Addr().String()
}

func newTLSRedirectTestServer(t *testing.T) *Server {
	t.Helper()
	dir := t.TempDir()
	srv, err := New(Config{
		Listen:     "127.0.0.1:0",
		TLSAddr:    ":8443",
		StateDir:   filepath.Join(dir, "state"),
		PairFile:   filepath.Join(dir, "pair.json"),
		DeviceName: "TLS Test",
		Version:    "test",
	}, modem.NewMock())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = srv.Shutdown(t.Context()) })
	return srv
}

func TestHTTPSPlaintextRedirect(t *testing.T) {
	srv := newTLSRedirectTestServer(t)
	addr := startTestHTTPS(t, srv)
	_, port, _ := net.SplitHostPort(addr)

	c, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	_, _ = io.WriteString(c, "GET /setup?from=safari HTTP/1.1\r\nHost: 192.168.9.1\r\nConnection: close\r\n\r\n")
	br := bufio.NewReader(c)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusFound {
		t.Fatalf("status: want 302, got %d", resp.StatusCode)
	}
	want := "https://192.168.9.1:" + port + "/setup?from=safari"
	if got := resp.Header.Get("Location"); got != want {
		t.Fatalf("Location: want %q, got %q", want, got)
	}
}

func TestHTTPSPlaintextRedirectHostWithPort(t *testing.T) {
	srv := newTLSRedirectTestServer(t)
	addr := startTestHTTPS(t, srv)
	_, port, _ := net.SplitHostPort(addr)

	c, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	// Host already carries the HTTPS port: must not be doubled.
	_, _ = io.WriteString(c, "GET / HTTP/1.1\r\nHost: 192.168.9.1:"+port+"\r\nConnection: close\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	resp.Body.Close()
	want := "https://192.168.9.1:" + port + "/"
	if got := resp.Header.Get("Location"); got != want {
		t.Fatalf("Location: want %q, got %q", want, got)
	}
	if strings.Contains(resp.Header.Get("Location"), ":"+port+":"+port) {
		t.Fatalf("port doubled: %q", resp.Header.Get("Location"))
	}
}

func TestHTTPSStillServesTLS(t *testing.T) {
	srv := newTLSRedirectTestServer(t)
	addr := startTestHTTPS(t, srv)

	hc := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12},
		},
	}
	resp, err := hc.Get("https://" + addr + "/api/v1/info")
	if err != nil {
		t.Fatalf("https get: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status: want 200, got %d", resp.StatusCode)
	}
}
