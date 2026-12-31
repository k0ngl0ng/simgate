package server

import (
	"bufio"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// plainRedirectListener sits in front of the HTTPS listener so that a plain
// HTTP request arriving on the HTTPS port (Safari typing "192.168.9.1:8443"
// without the scheme, an old bookmark, a curl without https://) is answered
// with a 302 to the same path over https instead of Go's bare
// "Client sent an HTTP request to an HTTPS server." 400.
//
// TLS connections (first byte 0x16, handshake record) are passed through
// untouched: Accept peeks one byte and hands the already-buffered connection
// back to the TLS server.
type plainRedirectListener struct {
	net.Listener
	port string // HTTPS port for the redirect target (from the bound address)
	diag func(format string, args ...any)
}

// errNotTLS marks a peeked connection that is not a TLS handshake record.
var errNotTLS = errors.New("not a TLS handshake")

// peekedConn replays bytes buffered by the peek ahead of the raw connection.
type peekedConn struct {
	net.Conn
	r io.Reader
}

func (c *peekedConn) Read(p []byte) (int, error) { return c.r.Read(p) }

func newPlainRedirectListener(ln net.Listener, diag func(string, ...any)) net.Listener {
	port := ""
	if _, p, err := net.SplitHostPort(ln.Addr().String()); err == nil && p != "" && p != "0" {
		port = p
	}
	return &plainRedirectListener{Listener: ln, port: port, diag: diag}
}

func (l *plainRedirectListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		br := bufio.NewReader(c)
		b, err := br.Peek(1)
		_ = c.SetReadDeadline(time.Time{})
		if err != nil {
			// Slow or dead client: drop it and keep accepting.
			_ = c.Close()
			continue
		}
		if b[0] != 0x16 { // TLS Handshake record; anything else is plaintext
			go l.redirect(c, br)
			continue
		}
		return &peekedConn{Conn: c, r: br}, nil
	}
}

// redirect reads the plaintext request and replies 302 to the https origin.
func (l *plainRedirectListener) redirect(c net.Conn, br *bufio.Reader) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	req, err := http.ReadRequest(br)
	hint := ""
	if err == nil {
		hint = req.Host
	}
	target := l.targetURL(hint, req)
	resp := &http.Response{
		StatusCode:    http.StatusFound,
		Status:        "302 Found",
		Proto:         "HTTP/1.1",
		ProtoMajor:    1,
		ProtoMinor:    1,
		Header:        http.Header{"Location": {target}, "Content-Type": {"text/html; charset=utf-8"}},
		Body:          io.NopCloser(strings.NewReader("<a href=\"" + target + "\">https</a>\n")),
		ContentLength: -1,
		Request:       req,
		Close:         true,
	}
	if err != nil {
		// Not an HTTP request at all: still send a readable hint (empty body
		// form is simpler here: write status line + headers by hand).
		resp.Body = http.NoBody
		resp.ContentLength = 0
	}
	_ = resp.Write(c)
	if l.diag != nil {
		l.diag("https: plain HTTP on %s → 302 %s", c.LocalAddr(), target)
	}
}

// targetURL builds https://<host>[:port]<path> from the Host header, falling
// back to the local address when the header is missing or junk.
func (l *plainRedirectListener) targetURL(hostHeader string, req *http.Request) string {
	host := strings.TrimSpace(hostHeader)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	host = strings.Trim(host, "[]")
	if host == "" || strings.ContainsAny(host, "/\\@ \t\r\n") {
		host = ""
		if la, ok := l.Addr().(*net.TCPAddr); ok && la.IP != nil && !la.IP.IsUnspecified() {
			host = la.IP.String()
		}
	}
	// IPv6 literal needs brackets when joined with a port.
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if l.port != "" && l.port != "443" {
		host = net.JoinHostPort(strings.Trim(host, "[]"), l.port)
	}
	u := &url.URL{Scheme: "https", Host: host, Path: "/"}
	if req != nil && req.URL != nil {
		if p := req.URL.Path; p != "" {
			u.Path = p
		}
		if req.URL.RawQuery != "" {
			u.RawQuery = req.URL.RawQuery
		}
	}
	return u.String()
}
