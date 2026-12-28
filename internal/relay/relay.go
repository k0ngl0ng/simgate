// Package relay implements the optional public relay used to reach a device
// from outside its LAN.
//
// Transport: the device keeps an outbound TCP connection to the relay and
// speaks HTTP over Yamux streams multiplexed on that connection. The relay's
// HTTP handler exposes each device under /d/<deviceID>/ and reverse-proxies
// requests into a fresh Yamux stream. Because Yamux carries raw byte
// streams, SSE, chunked audio and every HTTP verb work unchanged.
package relay

import (
	"bufio"
	"context"
	"crypto/subtle"
	"crypto/tls"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"strings"
	"sync"
	"time"

	"github.com/hashicorp/yamux"
)

// ProtocolVersion is sent as the first line of the device -> relay handshake.
const ProtocolVersion = "SIMGATE/1"

// ServerConfig configures the relay server.
type ServerConfig struct {
	ControlAddr string            // device tunnel listener, e.g. ":7443"
	HTTPAddr    string            // app-facing HTTP, e.g. ":8080"
	Devices     map[string]string // deviceID -> shared secret
	// ControlCert/ControlKey enable TLS on the device tunnel (P0-1). Devices
	// pin the certificate SHA-256 fingerprint (-relay-fp). Leave both empty to
	// accept plaintext connections (legacy, not recommended).
	ControlCert string
	ControlKey  string
}

// Server is the relay.
type Server struct {
	cfg      ServerConfig
	sessions sync.Map // id -> *yamux.Session
	proxies  sync.Map // id -> *httputil.ReverseProxy
}

func NewServer(cfg ServerConfig) *Server {
	if cfg.ControlAddr == "" {
		cfg.ControlAddr = ":7443"
	}
	if cfg.HTTPAddr == "" {
		cfg.HTTPAddr = ":8080"
	}
	return &Server{cfg: cfg}
}

// Run starts the control listener and the HTTP listener; blocks until ctx is done or an error occurs.
func (s *Server) Run(ctx context.Context) error {
	ctl, err := net.Listen("tcp", s.cfg.ControlAddr)
	if err != nil {
		return err
	}
	defer ctl.Close()
	go s.acceptLoop(ctx, ctl)

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"ok":true}`)
	})
	mux.HandleFunc("/d/", s.handleProxy)

	srv := &http.Server{Addr: s.cfg.HTTPAddr, Handler: mux}
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}()
	log.Printf("relay: control %s, http %s, %d device(s) configured", s.cfg.ControlAddr, s.cfg.HTTPAddr, len(s.cfg.Devices))
	err = srv.ListenAndServe()
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func (s *Server) acceptLoop(ctx context.Context, ln net.Listener) {
	var tlsCfg *tls.Config
	if s.cfg.ControlCert != "" || s.cfg.ControlKey != "" {
		cert, err := tls.LoadX509KeyPair(s.cfg.ControlCert, s.cfg.ControlKey)
		if err != nil {
			log.Printf("relay: control TLS disabled: %v", err)
			return
		}
		tlsCfg = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
	} else {
		log.Printf("relay: WARNING device tunnel is plaintext (no -tls-cert/-tls-key); configure TLS and -relay-fp on devices")
	}
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		if tlsCfg != nil {
			c = tls.Server(c, tlsCfg)
		}
		go s.handleDevice(ctx, c)
	}
}

func (s *Server) handleDevice(ctx context.Context, c net.Conn) {
	br := bufio.NewReader(c)
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, err := br.ReadString('\n')
	if err != nil {
		c.Close()
		return
	}
	_ = c.SetReadDeadline(time.Time{})
	f := strings.Fields(line)
	if len(f) != 3 || f[0] != ProtocolVersion {
		c.Close()
		return
	}
	id, secret := f[1], f[2]
	want, ok := s.cfg.Devices[id]
	if !ok || subtle.ConstantTimeCompare([]byte(secret), []byte(want)) != 1 {
		log.Printf("relay: rejected device %q from %s", id, c.RemoteAddr())
		c.Close()
		return
	}
	sess, err := yamux.Server(&bufferedConn{Conn: c, r: br}, nil)
	if err != nil {
		c.Close()
		return
	}
	if old, loaded := s.sessions.LoadOrStore(id, sess); loaded {
		_ = old.(*yamux.Session).Close()
		s.sessions.Store(id, sess)
	}
	log.Printf("relay: device %s online (%s)", id, c.RemoteAddr())
	select {
	case <-sess.CloseChan():
	case <-ctx.Done():
		_ = sess.Close()
	}
	s.sessions.CompareAndDelete(id, sess)
	log.Printf("relay: device %s offline", id)
}

func (s *Server) handleProxy(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/d/")
	i := strings.IndexByte(rest, '/')
	if i < 0 {
		// /d/<deviceID> -> /d/<deviceID>/ so relative URLs in the web app resolve.
		target := r.URL.Path + "/"
		if r.URL.RawQuery != "" {
			target += "?" + r.URL.RawQuery
		}
		http.Redirect(w, r, target, http.StatusMovedPermanently)
		return
	}
	if i == 0 {
		http.Error(w, "usage: /d/<deviceID>/...", http.StatusNotFound)
		return
	}
	id := rest[:i]
	sub := rest[i:] // starts with '/'
	if _, ok := s.sessions.Load(id); !ok {
		http.Error(w, "device offline", http.StatusBadGateway)
		return
	}
	rp := s.proxyFor(id)
	r2 := r.Clone(r.Context())
	r2.URL.Path = sub
	r2.URL.RawPath = ""
	rp.ServeHTTP(w, r2)
}

func (s *Server) proxyFor(id string) *httputil.ReverseProxy {
	if v, ok := s.proxies.Load(id); ok {
		return v.(*httputil.ReverseProxy)
	}
	rp := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.Out.URL.Scheme = "http"
			pr.Out.URL.Host = "device"
			pr.Out.Host = "device"
			pr.Out.Close = true // one HTTP exchange per Yamux stream
		},
		Transport:     &streamTransport{srv: s, id: id},
		FlushInterval: -1, // so SSE / audio chunks are not buffered
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			http.Error(w, "device unreachable: "+err.Error(), http.StatusBadGateway)
		},
	}
	v, _ := s.proxies.LoadOrStore(id, rp)
	return v.(*httputil.ReverseProxy)
}

// streamTransport dials a fresh Yamux stream and speaks one HTTP/1.1 exchange on it.
type streamTransport struct {
	srv *Server
	id  string
}

func (t *streamTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	v, ok := t.srv.sessions.Load(t.id)
	if !ok {
		return nil, errors.New("device offline")
	}
	sess := v.(*yamux.Session)
	st, err := sess.OpenStream()
	if err != nil {
		return nil, err
	}
	req2 := req.Clone(req.Context())
	req2.URL.Scheme = "http"
	req2.URL.Host = "device"
	req2.RequestURI = ""
	if err := req2.Write(st); err != nil {
		st.Close()
		return nil, err
	}
	br := bufio.NewReader(st)
	resp, err := http.ReadResponse(br, req2)
	if err != nil {
		st.Close()
		return nil, err
	}
	resp.Body = &streamBody{ReadCloser: resp.Body, st: st}
	return resp, nil
}

type streamBody struct {
	io.ReadCloser
	st   *yamux.Stream
	once sync.Once
}

func (b *streamBody) Close() error {
	err := b.ReadCloser.Close()
	b.once.Do(func() { b.st.Close() })
	return err
}

type bufferedConn struct {
	net.Conn
	r *bufio.Reader
}

func (b *bufferedConn) Read(p []byte) (int, error) { return b.r.Read(p) }
