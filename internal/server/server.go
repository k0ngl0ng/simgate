// Package server is the device-side HTTP API for SIMGate.
//
// It exposes the modem to LAN clients (the web PWA and native apps) and is
// the same handler chain that the relay forwards to when the device is
// reached remotely (see internal/relay).
package server

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"simgate/internal/audioframe"
	"simgate/internal/modem"
	"simgate/internal/region"
	"simgate/internal/selfupdate"
	"simgate/internal/webui"
)

// Config configures the device API server.
type Config struct {
	Listen     string
	StateDir   string
	PairFile   string
	DeviceName string
	DeviceID   string
	Version    string
	PairTTL    time.Duration
	// TLSAddr optionally enables an HTTPS listener (e.g. ":8443") with a
	// locally generated CA/certificate for browser microphone access.
	TLSAddr string
}

// Client is a paired app (phone / browser).
type Client struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	TokenHash string    `json:"token_hash"`
	CreatedAt time.Time `json:"created_at"`
	// Instance is an optional stable per-install id (PWA localStorage / app
	// keychain). A re-pair from the same instance replaces its old entry
	// instead of piling up duplicates; empty for legacy clients.
	Instance string `json:"instance,omitempty"`
}

type stateFile struct {
	DeviceID string   `json:"device_id"`
	Clients  []Client `json:"clients"`
}

// PairCode is the pairing window written by `simgated pair`. The on-disk JSON
// only contains the code's SHA-256 (code_hash), never the code itself; Code is
// populated in memory for the caller that generated the window.
type PairCode struct {
	CodeHash string `json:"code_hash,omitempty"`
	Expires  int64  `json:"expires"`
	Code     string `json:"-"`
}

type relaStatus struct {
	State string
	Error string
}

// Server is the device HTTP API.
type Server struct {
	cfg     Config
	modem   modem.Modem
	mux     *http.ServeMux
	httpSv  *http.Server
	httpsSv *http.Server
	tls     *tlsBundle

	mu      sync.Mutex
	clients []Client

	subMu  sync.Mutex
	subs   map[int]chan modem.Event
	subSeq int

	audioMu sync.Mutex
	audio   map[string]modem.AudioSession
	inMu    sync.Mutex
	inSeen  map[string]bool // call ids whose first uplink POST was logged

	pairLim *pairLimiter

	// ops dedupes side-effecting requests that carry a request_id
	// (SMS send, dial), persisted to <StateDir>/ops.json.
	ops *opStore

	// push delivers Web Push notifications (incoming calls) to subscribed
	// browser / home-screen web app clients. State in <StateDir>/webpush/.
	push *pushStore

	// updater handles signed self-updates (nil = endpoint disabled).
	updater *selfupdate.Updater

	audioStatMu sync.Mutex
	audioStats  map[string]*AudioStat

	relayMu sync.Mutex
	relay   string

	// diag keeps the last few hundred event/request log lines in memory so the
	// app (or ssh) can see whether call.update events and client polls arrive.
	diagMu sync.Mutex
	diag   []string

	startedAt time.Time
}

// New creates the server, loading persisted state (device ID + paired clients).
func New(cfg Config, m modem.Modem) (*Server, error) {
	if cfg.Listen == "" {
		cfg.Listen = ":8080"
	}
	if cfg.PairTTL <= 0 {
		cfg.PairTTL = 120 * time.Second
	}
	if cfg.StateDir == "" {
		cfg.StateDir = "."
	}
	if cfg.PairFile == "" {
		cfg.PairFile = filepath.Join(os.TempDir(), "simgate-pair.json")
	}
	s := &Server{
		cfg:        cfg,
		modem:      m,
		mux:        http.NewServeMux(),
		subs:       map[int]chan modem.Event{},
		audio:      map[string]modem.AudioSession{},
		inSeen:     map[string]bool{},
		audioStats: map[string]*AudioStat{},
		pairLim:    newPairLimiter(),
		startedAt:  time.Now(),
	}
	// Voice-path events (tap spawns/exits, ALSA stderr, recycles, session
	// open/close) go into the same in-memory diagnostic ring as API events.
	modem.AudioDebugf = s.diagf
	if err := s.loadState(); err != nil {
		return nil, err
	}
	s.ops = newOpStore(filepath.Join(cfg.StateDir, "ops.json"))
	s.push = newPushStore(filepath.Join(cfg.StateDir, "webpush"))
	s.routes()
	s.httpSv = &http.Server{Addr: cfg.Listen, Handler: s.mux}
	if cfg.TLSAddr != "" {
		b, err := ensureTLS(filepath.Join(cfg.StateDir, "tls"))
		if err != nil {
			return nil, fmt.Errorf("tls: %w", err)
		}
		s.tls = b
		s.httpsSv = &http.Server{
			Addr:              cfg.TLSAddr,
			Handler:           s.mux,
			TLSConfig:         &tls.Config{Certificates: []tls.Certificate{b.cert}, MinVersion: tls.VersionTLS12},
			ReadHeaderTimeout: 10 * time.Second,
		}
	}
	return s, nil
}

// ---------------------------------------------------------------- state

func (s *Server) statePath() string { return filepath.Join(s.cfg.StateDir, "state.json") }

func (s *Server) loadState() error {
	if err := os.MkdirAll(s.cfg.StateDir, 0o700); err != nil {
		return err
	}
	b, err := os.ReadFile(s.statePath())
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	if err == nil {
		var st stateFile
		if json.Unmarshal(b, &st) == nil {
			s.clients = st.Clients
			if s.cfg.DeviceID == "" {
				s.cfg.DeviceID = st.DeviceID
			}
		}
	}
	if s.cfg.DeviceID == "" {
		s.cfg.DeviceID = randHex(4)
	}
	if s.cfg.DeviceName == "" {
		s.cfg.DeviceName = "SIMGate " + s.cfg.DeviceID
	}
	return s.saveState()
}

func (s *Server) saveState() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	st := stateFile{DeviceID: s.cfg.DeviceID, Clients: s.clients}
	b, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.statePath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.statePath())
}

// DeviceID returns the persistent device id.
func (s *Server) DeviceID() string { return s.cfg.DeviceID }

// DeviceName returns the display name.
func (s *Server) DeviceName() string { return s.cfg.DeviceName }

// HasClients reports whether any app has been paired.
func (s *Server) HasClients() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.clients) > 0
}

// hashPairCode returns the value stored in the pair file for a 6-digit code.
func hashPairCode(code string) string {
	return sha256Hex("simgate-pair/v1:" + strings.TrimSpace(code))
}

// WritePairFile writes a fresh 6-digit pairing code valid for ttl to path.
// Only the code's hash is written to disk (the code itself is returned in
// memory to the caller). Used by the running daemon and by `simgated pair`.
func WritePairFile(path string, ttl time.Duration) (PairCode, error) {
	if ttl <= 0 {
		ttl = 120 * time.Second
	}
	code := fmt.Sprintf("%06d", randInt(1000000))
	pc := PairCode{Code: code, CodeHash: hashPairCode(code), Expires: time.Now().Add(ttl).Unix()}
	b, _ := json.Marshal(pc)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return pc, err
	}
	if err := os.WriteFile(path, b, 0o600); err != nil {
		return pc, err
	}
	return pc, nil
}

// OpenPairWindow generates a 6-digit code valid for ttl and writes PairFile.
func (s *Server) OpenPairWindow(ttl time.Duration) (PairCode, error) {
	if ttl <= 0 {
		ttl = s.cfg.PairTTL
	}
	return WritePairFile(s.cfg.PairFile, ttl)
}

func readPairCode(path string) (PairCode, error) {
	var pc PairCode
	b, err := os.ReadFile(path)
	if err != nil {
		return pc, err
	}
	err = json.Unmarshal(b, &pc)
	return pc, err
}

// SetRelay records the relay link state for display purposes.
func (s *Server) SetRelay(state, errMsg string) {
	s.relayMu.Lock()
	defer s.relayMu.Unlock()
	if errMsg != "" {
		s.relay = state + ": " + errMsg
	} else {
		s.relay = state
	}
}

func (s *Server) relayState() string {
	s.relayMu.Lock()
	defer s.relayMu.Unlock()
	return s.relay
}

// ---------------------------------------------------------------- routing

func (s *Server) routes() {
	s.mux.Handle("GET /", webui.Handler())

	s.mux.HandleFunc("GET /ca.crt", s.handleCACert)
	s.mux.HandleFunc("GET /setup", s.handleSetup)
	s.mux.HandleFunc("GET /api/v1/info", s.handleInfo)
	s.mux.HandleFunc("POST /api/v1/pair", s.handlePair)

	s.mux.HandleFunc("GET /api/v1/status", s.auth(s.handleStatus))
	s.mux.HandleFunc("GET /api/v1/sms", s.auth(s.handleSMSList))
	s.mux.HandleFunc("POST /api/v1/sms", s.auth(s.handleSMSSend))
	s.mux.HandleFunc("DELETE /api/v1/sms/{id}", s.auth(s.handleSMSDelete))
	s.mux.HandleFunc("GET /api/v1/sim", s.auth(s.handleSIMInfo))
	s.mux.HandleFunc("GET /api/v1/battery", s.auth(s.handleBattery))
	s.mux.HandleFunc("GET /api/v1/region", s.auth(s.handleRegion))
	s.mux.HandleFunc("GET /api/v1/calls", s.auth(s.handleCalls))
	s.mux.HandleFunc("POST /api/v1/call/dial", s.auth(s.handleDial))
	s.mux.HandleFunc("POST /api/v1/call/answer", s.auth(s.handleAnswer))
	s.mux.HandleFunc("POST /api/v1/call/hangup", s.auth(s.handleHangup))
	s.mux.HandleFunc("POST /api/v1/call/hold", s.auth(s.handleHold))
	s.mux.HandleFunc("POST /api/v1/call/resume", s.auth(s.handleResume))
	s.mux.HandleFunc("POST /api/v1/call/dtmf", s.auth(s.handleDTMF))
	s.mux.HandleFunc("GET /api/v1/events", s.auth(s.handleEvents))
	s.mux.HandleFunc("GET /api/v1/audio/out", s.auth(s.handleAudioOut))
	s.mux.HandleFunc("POST /api/v1/audio/in", s.auth(s.handleAudioIn))
	s.mux.HandleFunc("GET /api/v1/clients", s.auth(s.handleClients))
	s.mux.HandleFunc("POST /api/v1/pair/code", s.auth(s.handlePairCode))
	s.mux.HandleFunc("POST /api/v1/system/update", s.auth(s.handleSystemUpdate))
	s.mux.HandleFunc("DELETE /api/v1/clients/{id}", s.auth(s.handleClientDelete))
	s.mux.HandleFunc("GET /api/v1/diag", s.auth(s.handleDiag))
	s.mux.HandleFunc("GET /api/v1/push/key", s.auth(s.handlePushKey))
	s.mux.HandleFunc("POST /api/v1/push/subscribe", s.auth(s.handlePushSubscribe))
	s.mux.HandleFunc("POST /api/v1/push/unsubscribe", s.auth(s.handlePushUnsubscribe))
	s.mux.HandleFunc("POST /api/v1/push/test", s.auth(s.handlePushTest))
}

// diagf appends one timestamped line to the in-memory diagnostic ring.
func (s *Server) diagf(format string, args ...any) {
	line := time.Now().Format("15:04:05.000") + " " + fmt.Sprintf(format, args...)
	s.diagMu.Lock()
	s.diag = append(s.diag, line)
	if len(s.diag) > 800 {
		s.diag = append([]string(nil), s.diag[len(s.diag)-800:]...)
	}
	s.diagMu.Unlock()
}

// handleDiag returns the recent diagnostic lines (events, pairings, polls,
// call commands). Handy when the iPhone is not alerting: it shows whether the
// device emitted a ringing event and whether the app was still polling.
func (s *Server) handleDiag(w http.ResponseWriter, r *http.Request, c *Client) {
	s.diagMu.Lock()
	lines := append([]string(nil), s.diag...)
	s.diagMu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{
		"now":   time.Now().Format(time.RFC3339Nano),
		"count": len(lines),
		"lines": lines,
		"audio": s.audioStatsSnapshot(),
	})
}

// Handler returns the HTTP handler (embedding, tests).
func (s *Server) Handler() http.Handler { return s.mux }

// Start runs the event fan-out and the HTTP (and optional HTTPS) server (blocking).
func (s *Server) Start() error {
	go s.fanout()
	log.Printf("simgate: device %s (%s) listening on %s", s.cfg.DeviceID, s.cfg.DeviceName, s.cfg.Listen)
	if s.httpsSv != nil {
		ln, err := net.Listen("tcp", s.httpsSv.Addr)
		if err != nil {
			log.Printf("simgate: HTTPS 监听失败: %v", err)
		} else {
			log.Printf("simgate: HTTPS (voice mic on iPhone) listening on %s", ln.Addr())
			wrapped := newPlainRedirectListener(ln, s.diagf)
			go func() {
				if err := s.httpsSv.ServeTLS(wrapped, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
					log.Printf("simgate: HTTPS 退出: %v", err)
				}
			}()
		}
	}
	err := s.httpSv.ListenAndServe()
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// Shutdown stops the HTTP servers and closes audio sessions.
func (s *Server) Shutdown(ctx context.Context) error {
	s.audioMu.Lock()
	for id, a := range s.audio {
		_ = a.Close()
		delete(s.audio, id)
	}
	s.audioMu.Unlock()
	err := s.httpSv.Shutdown(ctx)
	if s.httpsSv != nil {
		if e2 := s.httpsSv.Shutdown(ctx); err == nil {
			err = e2
		}
	}
	return err
}

// ---------------------------------------------------------------- local CA / setup

func (s *Server) handleCACert(w http.ResponseWriter, r *http.Request) {
	if s.tls == nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "application/x-x509-ca-cert")
	w.Header().Set("Content-Disposition", `attachment; filename="simgate-ca.crt"`)
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(s.tls.caPEM)
}

func (s *Server) handleSetup(w http.ResponseWriter, r *http.Request) {
	if s.tls == nil {
		http.NotFound(w, r)
		return
	}
	host := r.Host
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	_, port, _ := net.SplitHostPort(s.cfg.TLSAddr)
	if port == "" {
		port = "8443"
	}
	httpsURL := "https://" + net.JoinHostPort(host, port) + "/"
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	fmt.Fprintf(w, setupPage, httpsURL, httpsURL, host)
}

const setupPage = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>SIMGate · 开启手机通话音频</title>
<style>
:root{color-scheme:light dark}body{font:16px/1.6 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;margin:0;padding:24px 18px;max-width:640px;margin:auto;background:#f5f5f7;color:#111}
@media(prefers-color-scheme:dark){body{background:#000;color:#eee}.card{background:#1c1c1e!important}}
h1{font-size:22px;margin:8px 0 6px}h2{font-size:17px;margin:22px 0 6px}
.card{background:#fff;border-radius:14px;padding:16px 18px;margin:14px 0;box-shadow:0 1px 3px rgba(0,0,0,.08)}
a.btn{display:inline-block;margin:8px 8px 0 0;padding:10px 16px;border-radius:10px;background:#0a84ff;color:#fff;text-decoration:none;font-weight:600}
a.btn.ghost{background:#8e8e93}ol{padding-left:22px;margin:8px 0}li{margin:6px 0}
.tip{color:#8e8e93;font-size:14px}
code{background:rgba(127,127,127,.18);padding:1px 6px;border-radius:6px}
</style></head><body>
<h1>开启 iPhone 通话音频</h1>
<p class="tip">局域网通话的听筒声音不需要做任何设置；要让 iPhone 的麦克风把你说的话送回设备（双向通话），浏览器要求页面是 HTTPS。设备已自带本地证书，按下面 4 步信任一次即可，不需要外网。</p>
<div class="card">
<h2>1. 下载并安装证书</h2>
<a class="btn" href="/ca.crt">下载 SIMGate 证书</a>
<p class="tip">用 Safari 打开本页后点上面的按钮，会提示“此网站正尝试下载一个配置描述文件”，选择「允许」。</p>
</div>
<div class="card">
<h2>2. 安装描述文件</h2>
<p>打开 <b>设置</b> → 顶部「已下载描述文件」（或 <b>通用 → VPN 与设备管理</b>）→ 选中 <b>SIMGate Local CA</b> → 安装。</p>
</div>
<div class="card">
<h2>3. 信任证书</h2>
<p>打开 <b>设置 → 通用 → 关于本机 → 证书信任设置</b>，打开 <b>SIMGate Local CA</b> 的开关。</p>
</div>
<div class="card">
<h2>4. 用 HTTPS 打开并重新配对</h2>
<a class="btn" href="%s">打开 %s</a>
<p class="tip">第一次打开 HTTPS 地址后需要重新配对一次（配对码在设备上运行 <code>/usr/bin/simgated pair</code> 生成，或在 <code>http://%s:7681</code> 的终端里运行）。配对后把页面「添加到主屏幕」，之后直接打开即可双向通话。</p>
</div>
</body></html>`

func (s *Server) httpsPort() string {
	if s.httpsSv == nil {
		return ""
	}
	_, port, err := net.SplitHostPort(s.httpsSv.Addr)
	if err != nil {
		return ""
	}
	return port
}

// ---------------------------------------------------------------- fan-out

func (s *Server) fanout() {
	for ev := range s.modem.Events() {
		switch {
		case ev.Type == "call.update" && ev.Call != nil:
			s.diagf("event call.update id=%s num=%s dir=%s state=%s", ev.Call.ID, ev.Call.Number, ev.Call.Dir, ev.Call.State)
		case ev.Type == "sms.new" && ev.SMS != nil:
			s.diagf("event sms.new id=%s from=%s", ev.SMS.ID, ev.SMS.Peer)
		}
		if ev.Type == "call.update" && ev.Call != nil && ev.Call.State == "ended" {
			s.closeAudio(ev.Call.ID)
		}
		if ev.Type == "call.update" && ev.Call != nil && ev.Call.State == "ringing" && ev.Call.Dir == "in" {
			s.pushIncomingCall(ev.Call)
		}
		s.subMu.Lock()
		for _, ch := range s.subs {
			select {
			case ch <- ev:
			default:
				// Slow subscriber (relay path): drop the oldest queued event
				// and enqueue this one instead of silently losing the newest
				// state transition (e.g. call ended).
				select {
				case <-ch:
				default:
				}
				select {
				case ch <- ev:
				default:
				}
			}
		}
		s.subMu.Unlock()
	}
}

func (s *Server) closeAudio(callID string) {
	s.audioMu.Lock()
	defer s.audioMu.Unlock()
	if a, ok := s.audio[callID]; ok {
		_ = a.Close()
		delete(s.audio, callID)
	}
	s.inMu.Lock()
	delete(s.inSeen, callID)
	s.inMu.Unlock()
}

// ---------------------------------------------------------------- auth

type ctxKey int

const clientKey ctxKey = 1

func (s *Server) tokenFromRequest(r *http.Request) string {
	h := r.Header.Get("Authorization")
	if strings.HasPrefix(strings.ToLower(h), "bearer ") {
		return strings.TrimSpace(h[7:])
	}
	return r.URL.Query().Get("token")
}

func (s *Server) clientByToken(token string) *Client {
	if token == "" {
		return nil
	}
	h := sha256.Sum256([]byte(token))
	want := hex.EncodeToString(h[:])
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.clients {
		if subtle.ConstantTimeCompare([]byte(s.clients[i].TokenHash), []byte(want)) == 1 {
			c := s.clients[i]
			return &c
		}
	}
	return nil
}

func (s *Server) auth(h func(w http.ResponseWriter, r *http.Request, c *Client)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		c := s.clientByToken(s.tokenFromRequest(r))
		if c == nil {
			writeErr(w, http.StatusUnauthorized, "未配对或令牌无效")
			return
		}
		h(w, r, c)
	}
}

// ---------------------------------------------------------------- handlers

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

// writeUnconfirmed reports that a modem command timed out, so the caller must
// refresh state before deciding whether to retry (never blindly resend).
func writeUnconfirmed(w http.ResponseWriter, msg string) {
	writeJSON(w, http.StatusGatewayTimeout, map[string]string{"error": msg, "code": "unconfirmed"})
}

// isUnconfirmed recognises timeout-shaped errors from the backends.
func isUnconfirmed(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "timeout") || strings.Contains(msg, "timed out") ||
		strings.Contains(msg, "deadline exceeded")
}

func decodeJSON(r *http.Request, v any) error {
	ct := r.Header.Get("Content-Type")
	if !strings.Contains(ct, "application/json") {
		return errors.New("Content-Type must be application/json")
	}
	defer r.Body.Close()
	dec := json.NewDecoder(io.LimitReader(r.Body, 1<<20))
	return dec.Decode(v)
}

// audioCapable is an optional interface a backend implements to say whether
// voice PCM is usable at runtime (e.g. AT only when arecord/aplay are set).
type audioCapable interface{ AudioAvailable() bool }

func (s *Server) audioAvailable() bool {
	if c, ok := s.modem.(audioCapable); ok {
		return c.AudioAvailable()
	}
	return true
}

func (s *Server) handleInfo(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"product":   "SIMGate",
		"version":   s.cfg.Version,
		"device_id": s.cfg.DeviceID,
		"name":      s.cfg.DeviceName,
		"backend":   s.modem.Name(),
		"paired":    s.HasClients(),
		"audio":     s.audioAvailable(),
		"https":     s.httpsPort(),
		"features": map[string]bool{
			"hold":          true,
			"sms_delete":    true,
			"region":        true,
			"audio_enc":     true,
			"idempotency":   true,
			"battery":       true,
			"sms_card":      s.smsCardSupported(),
			"pair_code":     true,
			"system_update": s.updater != nil,
		},
	})
}

// validInstance accepts a client-generated install id: 8–64 chars of
// [A-Za-z0-9_-] (UUIDs and hex random ids both fit). Empty or junk is dropped.
func validInstance(s string) bool {
	if len(s) < 8 || len(s) > 64 {
		return false
	}
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
		default:
			return false
		}
	}
	return true
}

func (s *Server) handlePair(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if ok, retry, why := s.pairLim.allow(ip); !ok {
		secs := int(retry.Seconds()) + 1
		if secs < 1 {
			secs = 1
		}
		s.diagf("pair rejected: rate limited ip=%s reason=%s retry=%ds", ip, why, secs)
		w.Header().Set("Retry-After", strconv.Itoa(secs))
		writeErr(w, http.StatusTooManyRequests, "配对尝试过于频繁，请稍后再试")
		return
	}
	s.pairLim.recordAttempt(ip)
	var req struct {
		Code     string `json:"code"`
		Name     string `json:"name"`
		Instance string `json:"instance"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "请求格式错误: "+err.Error())
		return
	}
	if req.Name == "" {
		req.Name = "device"
	}
	if !validInstance(req.Instance) {
		req.Instance = ""
	}
	pc, err := readPairCode(s.cfg.PairFile)
	if err != nil || pc.CodeHash == "" || time.Now().Unix() > pc.Expires {
		s.diagf("pair denied ip=%s: window closed or expired", ip)
		writeErr(w, http.StatusForbidden, "配对未开启或已过期：请在设备上运行 `simgated pair`")
		return
	}
	got := hashPairCode(req.Code)
	if subtle.ConstantTimeCompare([]byte(got), []byte(pc.CodeHash)) != 1 {
		s.pairLim.recordResult(ip, false)
		s.diagf("pair failed ip=%s: wrong code", ip)
		writeErr(w, http.StatusForbidden, "配对码不正确")
		return
	}
	token := randHex(32)
	c := Client{ID: randHex(4), Name: req.Name, TokenHash: sha256Hex(token), CreatedAt: time.Now(), Instance: req.Instance}
	s.mu.Lock()
	replaced := 0
	if req.Instance != "" {
		kept := s.clients[:0]
		for _, old := range s.clients {
			if old.Instance == req.Instance {
				replaced++
				continue
			}
			kept = append(kept, old)
		}
		s.clients = kept
	}
	s.clients = append(s.clients, c)
	s.mu.Unlock()
	if err := s.saveState(); err != nil {
		writeErr(w, http.StatusInternalServerError, "保存配对信息失败")
		return
	}
	s.pairLim.recordResult(ip, true)
	if replaced > 0 {
		s.diagf("pair replaced %d stale client(s) for instance %s", replaced, req.Instance)
	}
	s.diagf("paired client %s (%s) ip=%s", c.Name, c.ID, ip)
	_ = os.Remove(s.cfg.PairFile) // one-shot code
	writeJSON(w, http.StatusOK, map[string]any{
		"token":     token,
		"client":    c,
		"device_id": s.cfg.DeviceID,
		"name":      s.cfg.DeviceName,
	})
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request, c *Client) {
	st, err := s.modem.Status(r.Context())
	if err != nil {
		st = modem.Status{Backend: s.modem.Name(), Error: err.Error()}
	}
	calls, _ := s.modem.ActiveCalls(r.Context())
	if calls == nil {
		calls = []modem.Call{}
	}
	pairOpen := false
	if pc, err := readPairCode(s.cfg.PairFile); err == nil && pc.CodeHash != "" && time.Now().Unix() <= pc.Expires {
		pairOpen = true
	}
	// Do not log idle status polls: with 2 s app polling the 800-line ring
	// filled in minutes and pushed real call/audio events out. Only calls in
	// progress or modem errors are worth a line.
	if len(calls) > 0 || st.Error != "" {
		s.diagf("status by %s calls=%d err=%q", c.Name, len(calls), st.Error)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"modem":     st,
		"calls":     calls,
		"battery":   modem.ReadBattery(),
		"device":    map[string]any{"id": s.cfg.DeviceID, "name": s.cfg.DeviceName, "version": s.cfg.Version, "backend": s.modem.Name(), "uptime": int(time.Since(s.startedAt).Seconds())},
		"relay":     s.relayState(),
		"pair_open": pairOpen,
	})
}

// smsCardSupported reports whether the backend can submit an SMS through a
// chosen SIM card (dual-SIM devices).
func (s *Server) smsCardSupported() bool {
	_, ok := s.modem.(modem.CardSMSSender)
	return ok
}

// handleBattery returns the battery snapshot (also embedded in /status).
func (s *Server) handleBattery(w http.ResponseWriter, r *http.Request, c *Client) {
	writeJSON(w, http.StatusOK, map[string]any{"battery": modem.ReadBattery()})
}

// handleSIMInfo lists the SIM slots and the active card.
func (s *Server) handleSIMInfo(w http.ResponseWriter, r *http.Request, c *Client) {
	p, ok := s.modem.(modem.SIMInfoProvider)
	if !ok {
		writeJSON(w, http.StatusOK, map[string]any{
			"sim": modem.SIMInfo{
				Active: 0,
				Slots:  []modem.SIMSlot{{Card: 0, Name: "SIM1", Present: true, Active: true}},
			},
		})
		return
	}
	info, err := p.SIMInfo(r.Context())
	if err != nil {
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sim": info})
}

func (s *Server) handleSMSList(w http.ResponseWriter, r *http.Request, c *Client) {
	list, err := s.modem.ListSMS(r.Context())
	if err != nil {
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	if list == nil {
		list = []modem.SMS{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"sms": list})
}

func (s *Server) handleSMSSend(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		To        string `json:"to"`
		Text      string `json:"text"`
		RequestID string `json:"request_id"`
		Card      *int   `json:"card"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "请求格式错误")
		return
	}
	if req.To == "" || req.Text == "" {
		writeErr(w, http.StatusBadRequest, "收件人和内容不能为空")
		return
	}
	if req.Card != nil && *req.Card != 0 && *req.Card != 1 {
		writeErr(w, http.StatusBadRequest, "card 只能是 0（卡一）或 1（卡二）")
		return
	}
	var cardSender modem.CardSMSSender
	if req.Card != nil {
		var ok bool
		cardSender, ok = s.modem.(modem.CardSMSSender)
		if !ok {
			writeErr(w, http.StatusBadRequest, "此设备不支持指定 SIM 卡发送短信")
			return
		}
	}
	reqID := strings.TrimSpace(req.RequestID)
	if reqID != "" && !validRequestID(reqID) {
		writeErr(w, http.StatusBadRequest, "request_id 格式无效（8–128 位字母、数字、_.:-）")
		return
	}
	if reqID != "" {
		hashParts := []string{opKindSMS, req.To, req.Text}
		if req.Card != nil {
			hashParts = append(hashParts, "card="+strconv.Itoa(*req.Card))
		}
		hash := opPayloadHash(hashParts...)
		if s.replayOp(w, c, opKindSMS, reqID, hash) {
			return
		}
	}
	ctx := r.Context()
	if reqID != "" {
		// Detach from the client connection: if the network drops mid-send the
		// modem command still finishes and its outcome is recorded, so a retry
		// with the same request_id gets the result instead of a second send.
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.WithoutCancel(r.Context()), 45*time.Second)
		defer cancel()
	}
	var sms modem.SMS
	var err error
	if req.Card != nil {
		sms, err = cardSender.SendSMSOnCard(ctx, req.To, req.Text, *req.Card)
	} else {
		sms, err = s.modem.SendSMS(ctx, req.To, req.Text)
	}
	if err != nil {
		cardTag := ""
		if req.Card != nil {
			cardTag = fmt.Sprintf(" card=%d", *req.Card)
		}
		s.diagf("sms to %s%s by %s FAILED: %v", req.To, cardTag, c.Name, err)
		if isUnconfirmed(err) || (reqID != "" && errors.Is(err, context.Canceled)) {
			if reqID != "" {
				s.ops.finish(c.ID, reqID, opUncertain, nil)
			}
			writeUnconfirmed(w, "发送结果未确认，请先核对收件情况，不要直接重发")
			return
		}
		if reqID != "" {
			s.ops.drop(c.ID, reqID) // definitive failure: safe to reuse the id
		}
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	if req.Card != nil {
		s.diagf("sms to %s by %s (card %d) -> %s", req.To, c.Name, *req.Card, sms.ID)
	} else {
		s.diagf("sms to %s by %s -> %s", req.To, c.Name, sms.ID)
	}
	if reqID != "" {
		body, _ := json.Marshal(map[string]any{"sms": sms})
		s.ops.finish(c.ID, reqID, opDone, body)
	}
	writeJSON(w, http.StatusOK, map[string]any{"sms": sms})
}

func (s *Server) handleSMSDelete(w http.ResponseWriter, r *http.Request, c *Client) {
	id := r.PathValue("id")
	if id == "" {
		writeErr(w, http.StatusBadRequest, "需要短信 id")
		return
	}
	err := s.modem.DeleteSMS(r.Context(), id)
	if err != nil {
		s.diagf("sms delete %s by %s FAILED: %v", id, c.Name, err)
		switch {
		case errors.Is(err, modem.ErrNotFound):
			writeErr(w, http.StatusNotFound, "短信不存在")
		case errors.Is(err, modem.ErrUnsupported):
			writeErr(w, http.StatusNotImplemented, "此模块不支持删除短信")
		case isUnconfirmed(err):
			writeUnconfirmed(w, "删除结果未确认，请刷新核对，不要立即重复删除")
		default:
			writeErr(w, http.StatusBadGateway, err.Error())
		}
		return
	}
	s.diagf("sms delete %s by %s ok", id, c.Name)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleRegion looks up the offline Chinese region table for a number.
func (s *Server) handleRegion(w http.ResponseWriter, r *http.Request, c *Client) {
	num := strings.TrimSpace(r.URL.Query().Get("number"))
	if num == "" {
		writeErr(w, http.StatusBadRequest, "需要 number 参数")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"number": num, "region": region.Lookup(num)})
}

func (s *Server) handleCalls(w http.ResponseWriter, r *http.Request, c *Client) {
	calls, err := s.modem.ActiveCalls(r.Context())
	if err != nil {
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	if calls == nil {
		calls = []modem.Call{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"calls": calls})
}

func (s *Server) handleDial(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		Number    string `json:"number"`
		RequestID string `json:"request_id"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Number == "" {
		writeErr(w, http.StatusBadRequest, "需要号码")
		return
	}
	reqID := strings.TrimSpace(req.RequestID)
	if reqID != "" && !validRequestID(reqID) {
		writeErr(w, http.StatusBadRequest, "request_id 格式无效（8–128 位字母、数字、_.:-）")
		return
	}
	if reqID != "" {
		hash := opPayloadHash(opKindDial, req.Number)
		if s.replayOp(w, c, opKindDial, reqID, hash) {
			return
		}
	}
	ctx := r.Context()
	if reqID != "" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.WithoutCancel(r.Context()), 45*time.Second)
		defer cancel()
	}
	call, err := s.modem.Dial(ctx, req.Number)
	if err != nil {
		s.diagf("dial %s by %s FAILED: %v", req.Number, c.Name, err)
		if isUnconfirmed(err) || (reqID != "" && errors.Is(err, context.Canceled)) {
			if reqID != "" {
				s.ops.finish(c.ID, reqID, opUncertain, nil)
			}
			writeUnconfirmed(w, "拨号结果未确认，请先查看通话状态，不要重复拨号")
			return
		}
		if reqID != "" {
			s.ops.drop(c.ID, reqID)
		}
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	s.diagf("dial %s by %s -> call %s", req.Number, c.Name, call.ID)
	if reqID != "" {
		body, _ := json.Marshal(map[string]any{"call": call})
		s.ops.finish(c.ID, reqID, opDone, body)
	}
	writeJSON(w, http.StatusOK, map[string]any{"call": call})
}

func (s *Server) handleAnswer(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		ID string `json:"id"`
	}
	if err := decodeJSON(r, &req); err != nil || req.ID == "" {
		writeErr(w, http.StatusBadRequest, "需要通话 id")
		return
	}
	if err := s.modem.Answer(r.Context(), req.ID); err != nil {
		s.diagf("answer %s by %s FAILED: %v", req.ID, c.Name, err)
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	s.diagf("answer %s by %s ok", req.ID, c.Name)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleHangup(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		ID string `json:"id"`
	}
	if err := decodeJSON(r, &req); err != nil || req.ID == "" {
		writeErr(w, http.StatusBadRequest, "需要通话 id")
		return
	}
	if err := s.modem.Hangup(r.Context(), req.ID); err != nil {
		s.diagf("hangup %s by %s FAILED: %v", req.ID, c.Name, err)
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	s.closeAudio(req.ID)
	s.diagf("hangup %s by %s ok", req.ID, c.Name)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleHold / handleResume park and retrieve the active call (call hold).
func (s *Server) handleHold(w http.ResponseWriter, r *http.Request, c *Client) {
	s.callHoldAction(w, r, c, true)
}
func (s *Server) handleResume(w http.ResponseWriter, r *http.Request, c *Client) {
	s.callHoldAction(w, r, c, false)
}

func (s *Server) callHoldAction(w http.ResponseWriter, r *http.Request, c *Client, hold bool) {
	var req struct {
		ID string `json:"id"`
	}
	if err := decodeJSON(r, &req); err != nil || req.ID == "" {
		writeErr(w, http.StatusBadRequest, "需要通话 id")
		return
	}
	verb := "resume"
	var err error
	if hold {
		verb = "hold"
		err = s.modem.Hold(r.Context(), req.ID)
	} else {
		err = s.modem.Resume(r.Context(), req.ID)
	}
	if err != nil {
		s.diagf("%s %s by %s FAILED: %v", verb, req.ID, c.Name, err)
		msg := err.Error()
		switch {
		case errors.Is(err, modem.ErrNotFound) || errors.Is(err, modem.ErrUnsupported) ||
			strings.Contains(msg, "通话已结束") || strings.Contains(msg, "未接通") ||
			strings.Contains(msg, "not active") || strings.Contains(msg, "call is"):
			writeErr(w, http.StatusConflict, msg)
		case isUnconfirmed(err):
			writeUnconfirmed(w, "操作结果未确认，请先查看通话状态，不要重复操作")
		default:
			writeErr(w, http.StatusBadGateway, msg)
		}
		return
	}
	s.diagf("%s %s by %s ok", verb, req.ID, c.Name)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleDTMF plays one in-call keypad tone (IVR menus, customer service).
func (s *Server) handleDTMF(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		ID    string `json:"id"`
		Digit string `json:"digit"`
	}
	if err := decodeJSON(r, &req); err != nil || req.ID == "" {
		writeErr(w, http.StatusBadRequest, "需要通话 id")
		return
	}
	if len(req.Digit) != 1 || !strings.Contains("0123456789*#", req.Digit) {
		writeErr(w, http.StatusBadRequest, "无效的按键")
		return
	}
	if err := s.modem.SendDTMF(r.Context(), req.ID, req.Digit); err != nil {
		s.diagf("dtmf %s on %s by %s FAILED: %v", req.Digit, req.ID, c.Name, err)
		msg := err.Error()
		if strings.Contains(msg, "通话已结束") || strings.Contains(msg, "未接通") ||
			strings.Contains(msg, "not active") {
			writeErr(w, http.StatusConflict, msg)
			return
		}
		writeErr(w, http.StatusBadGateway, msg)
		return
	}
	s.diagf("dtmf %s on %s by %s ok", req.Digit, req.ID, c.Name)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handlePairCode opens a fresh one-shot pairing window on behalf of an
// already-paired client (the admin page's "生成配对码" button). It is the
// HTTP equivalent of running `simgated pair`: the new code replaces any
// previous window and is consumed by the next successful POST /api/v1/pair.
func (s *Server) handlePairCode(w http.ResponseWriter, r *http.Request, c *Client) {
	var req struct {
		TTLSeconds int `json:"ttl_seconds"`
	}
	if r.ContentLength != 0 {
		if err := decodeJSON(r, &req); err != nil {
			writeErr(w, http.StatusBadRequest, "请求格式错误: "+err.Error())
			return
		}
	}
	ttl := req.TTLSeconds
	if ttl <= 0 {
		ttl = 600
	}
	if ttl < 60 {
		ttl = 60
	}
	if ttl > 3600 {
		ttl = 3600
	}
	pc, err := s.OpenPairWindow(time.Duration(ttl) * time.Second)
	if err != nil {
		s.diagf("pair code issue failed by %s: %v", c.Name, err)
		writeErr(w, http.StatusInternalServerError, "生成配对码失败")
		return
	}
	s.diagf("pair code issued by %s (%s) ttl=%ds expires=%d", c.Name, c.ID, ttl, pc.Expires)
	writeJSON(w, http.StatusOK, map[string]any{
		"code":       pc.Code,
		"expires_at": pc.Expires,
		"expires_in": ttl,
	})
}

func (s *Server) handleClients(w http.ResponseWriter, r *http.Request, c *Client) {
	s.mu.Lock()
	out := make([]map[string]any, 0, len(s.clients))
	for _, cl := range s.clients {
		out = append(out, map[string]any{"id": cl.ID, "name": cl.Name, "created_at": cl.CreatedAt, "instance": cl.Instance})
	}
	s.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"clients": out})
}

func (s *Server) handleClientDelete(w http.ResponseWriter, r *http.Request, c *Client) {
	id := r.PathValue("id")
	s.mu.Lock()
	kept := s.clients[:0]
	found := false
	for _, cl := range s.clients {
		if cl.ID == id {
			found = true
			continue
		}
		kept = append(kept, cl)
	}
	s.clients = kept
	s.mu.Unlock()
	if !found {
		writeErr(w, http.StatusNotFound, "客户端不存在")
		return
	}
	_ = s.saveState()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---------------------------------------------------------------- events

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request, c *Client) {
	fl, ok := w.(http.Flusher)
	if !ok {
		writeErr(w, http.StatusInternalServerError, "streaming unsupported")
		return
	}
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	ch := make(chan modem.Event, 64)
	s.subMu.Lock()
	s.subSeq++
	id := s.subSeq
	s.subs[id] = ch
	s.subMu.Unlock()
	s.diagf("sse open by %s (#%d, subs=%d)", c.Name, id, len(s.subs))
	defer func() {
		s.subMu.Lock()
		delete(s.subs, id)
		n := len(s.subs)
		s.subMu.Unlock()
		s.diagf("sse close by %s (#%d, subs=%d)", c.Name, id, n)
	}()

	fmt.Fprint(w, "retry: 3000\n\n")
	fl.Flush()
	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case ev := <-ch:
			b, _ := json.Marshal(ev)
			fmt.Fprintf(w, "event: %s\ndata: %s\n\n", ev.Type, b)
			fl.Flush()
		case <-ping.C:
			fmt.Fprint(w, ": ping\n\n")
			fl.Flush()
		case <-r.Context().Done():
			return
		}
	}
}

// ---------------------------------------------------------------- audio

func (s *Server) audioFor(ctx context.Context, callID string) (modem.AudioSession, error) {
	t0 := time.Now()
	s.audioMu.Lock()
	defer s.audioMu.Unlock()
	if w := time.Since(t0); w > 150*time.Millisecond {
		s.diagf("audio lock waited %dms call=%s", w.Milliseconds(), callID)
	}
	if a, ok := s.audio[callID]; ok {
		return a, nil
	}
	a, err := s.modem.OpenAudio(ctx, callID)
	if err != nil {
		return nil, err
	}
	s.audio[callID] = a
	return a, nil
}

func (s *Server) handleAudioOut(w http.ResponseWriter, r *http.Request, c *Client) {
	callID := r.URL.Query().Get("call")
	if callID == "" {
		writeErr(w, http.StatusBadRequest, "需要 call 参数")
		return
	}
	enc := r.URL.Query().Get("enc")
	if enc != "" && enc != audioframe.Version {
		writeErr(w, http.StatusBadRequest, "不支持的音频编码版本: "+enc)
		return
	}
	t0 := time.Now()
	opened := make(chan struct{})
	leave := make(chan struct{})
	defer close(leave)
	go func() {
		select {
		case <-opened:
		case <-leave:
		case <-time.After(2 * time.Second):
			s.diagf("audio/out call=%s by %s STILL WAITING for session after 2s", callID, c.Name)
		}
	}()
	a, err := s.audioFor(r.Context(), callID)
	close(opened)
	if err != nil {
		s.diagf("audio/out call=%s by %s OPEN FAILED after %dms: %v", callID, c.Name, time.Since(t0).Milliseconds(), err)
		if errors.Is(err, modem.ErrNoAudio) || errors.Is(err, modem.ErrUnsupported) {
			writeErr(w, http.StatusNotImplemented, err.Error())
			return
		}
		if r.Context().Err() != nil {
			return // caller went away while we were waiting; nobody to answer
		}
		writeErr(w, http.StatusNotFound, err.Error())
		return
	}
	fl, _ := w.(http.Flusher)
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	if enc == audioframe.Version {
		w.Header().Set("X-SIMGate-Audio", audioframe.Version)
	}
	w.WriteHeader(http.StatusOK)
	if fl != nil {
		fl.Flush()
	}
	var fw *audioframe.Writer
	if enc == audioframe.Version {
		key := audioframe.DeriveKey(c.TokenHash, s.cfg.DeviceID, "out")
		s.audioStatAdd(callID, func(st *AudioStat) { st.Enc = true })
		fw = audioframe.NewWriter(key, func(frame []byte) error {
			if _, werr := w.Write(frame); werr != nil {
				return werr
			}
			if fl != nil {
				fl.Flush()
			}
			s.audioStatAdd(callID, func(st *AudioStat) {
				st.OutFrames++
				st.OutBytes += int64(len(frame))
			})
			return nil
		})
		s.diagf("audio/out call=%s by %s enc=%s", callID, c.Name, audioframe.Version)
	} else {
		s.audioStatAdd(callID, nil)
	}
	s.diagf("audio/out call=%s by %s 200 sent at +%dms", callID, c.Name, time.Since(t0).Milliseconds())
	var total int64
	first := true
	defer func() {
		s.diagf("audio/out call=%s by %s ended: sent=%dB over %dms", callID, c.Name, total, time.Since(t0).Milliseconds())
	}()
	buf := make([]byte, 640)
	for {
		select {
		case <-r.Context().Done():
			return
		default:
		}
		var n int
		var err error
		if cr, ok := a.(interface {
			ReadContext(context.Context, []byte) (int, error)
		}); ok {
			n, err = cr.ReadContext(r.Context(), buf)
		} else {
			n, err = a.Read(buf)
		}
		if n > 0 {
			if first {
				first = false
				s.diagf("audio/out call=%s first pcm %dB at +%dms", callID, n, time.Since(t0).Milliseconds())
			}
			if fw != nil {
				// One PCM chunk -> one or more encrypted frames.
				if werr := fw.WritePCM(buf[:n], uint32(time.Now().UnixMilli())); werr != nil {
					s.diagf("audio/out call=%s write failed: %v", callID, werr)
					return
				}
			} else {
				if _, werr := w.Write(buf[:n]); werr != nil {
					s.diagf("audio/out call=%s write failed: %v", callID, werr)
					return
				}
				if fl != nil {
					fl.Flush()
				}
				s.audioStatAdd(callID, func(st *AudioStat) {
					st.OutFrames++
					st.OutBytes += int64(n)
				})
			}
			total += int64(n)
		}
		if err != nil {
			s.diagf("audio/out call=%s Read ended: %v", callID, err)
			return
		}
	}
}

func (s *Server) handleAudioIn(w http.ResponseWriter, r *http.Request, c *Client) {
	callID := r.URL.Query().Get("call")
	if callID == "" {
		writeErr(w, http.StatusBadRequest, "需要 call 参数")
		return
	}
	enc := r.URL.Query().Get("enc")
	if enc != "" && enc != audioframe.Version {
		writeErr(w, http.StatusBadRequest, "不支持的音频编码版本: "+enc)
		return
	}
	a, err := s.audioFor(r.Context(), callID)
	if err != nil {
		s.diagf("audio/in call=%s by %s OPEN FAILED: %v", callID, c.Name, err)
		if errors.Is(err, modem.ErrNoAudio) || errors.Is(err, modem.ErrUnsupported) {
			writeErr(w, http.StatusNotImplemented, err.Error())
			return
		}
		if r.Context().Err() != nil {
			return
		}
		writeErr(w, http.StatusNotFound, err.Error())
		return
	}
	defer r.Body.Close()
	s.inMu.Lock()
	firstPost := !s.inSeen[callID]
	s.inSeen[callID] = true
	s.inMu.Unlock()
	if firstPost {
		s.diagf("audio/in call=%s by %s first POST enc=%q", callID, c.Name, enc)
	}

	// Encrypted, authenticated frames (audio v2).
	if enc == audioframe.Version {
		key := audioframe.DeriveKey(c.TokenHash, s.cfg.DeviceID, "in")
		s.audioStatAdd(callID, func(st *AudioStat) { st.Enc = true })
		rd := audioframe.NewReader(key)
		buf := make([]byte, 4096)
		for {
			n, rerr := r.Body.Read(buf)
			if n > 0 {
				frames, derr := rd.Feed(buf[:n])
				for _, f := range frames {
					if _, werr := a.Write(f.Payload); werr != nil {
						s.diagf("audio/in call=%s by %s WRITE FAILED after frame %d: %v", callID, c.Name, f.Seq, werr)
						writeErr(w, http.StatusBadGateway, werr.Error())
						return
					}
					s.audioStatAdd(callID, func(st *AudioStat) {
						st.InFrames++
						st.InBytes += int64(len(f.Payload))
					})
				}
				if derr != nil {
					s.audioStatAdd(callID, func(st *AudioStat) { st.Dropped++ })
					s.diagf("audio/in call=%s by %s FRAME REJECTED: %v", callID, c.Name, derr)
					writeErr(w, http.StatusBadRequest, "音频帧无效: "+derr.Error())
					return
				}
			}
			if rerr != nil {
				break
			}
		}
		if rd.Buffered() > 0 {
			s.audioStatAdd(callID, func(st *AudioStat) { st.Dropped++ })
			s.diagf("audio/in call=%s by %s TRUNCATED frame: %dB left", callID, c.Name, rd.Buffered())
			writeErr(w, http.StatusBadRequest, "音频帧不完整")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}

	// Legacy raw PCM body (no confidentiality beyond the transport).
	s.audioStatAdd(callID, nil)
	buf := make([]byte, 640)
	for {
		n, rerr := r.Body.Read(buf)
		if n > 0 {
			if _, werr := a.Write(buf[:n]); werr != nil {
				s.diagf("audio/in call=%s by %s WRITE FAILED after %dB: %v", callID, c.Name, n, werr)
				writeErr(w, http.StatusBadGateway, werr.Error())
				return
			}
			s.audioStatAdd(callID, func(st *AudioStat) {
				st.InFrames++
				st.InBytes += int64(n)
			})
		}
		if rerr != nil {
			break
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---------------------------------------------------------------- helpers

func randHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		// crypto/rand failing is unrecoverable; fall back to time-based.
		for i := range b {
			b[i] = byte(time.Now().UnixNano() >> (i * 7))
		}
	}
	return hex.EncodeToString(b)
}

func randInt(n int) int {
	if n <= 0 {
		return 0
	}
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	v := int(b[0])<<24 | int(b[1])<<16 | int(b[2])<<8 | int(b[3])
	if v < 0 {
		v = -v
	}
	return v % n
}

func sha256Hex(s string) string {
	h := sha256.Sum256([]byte(s))
	return hex.EncodeToString(h[:])
}
