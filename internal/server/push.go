package server

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"time"

	"simgate/internal/modem"
	"simgate/internal/webpush"
)

// pushStore owns the device's VAPID key and the browser push subscriptions
// (home-screen web app / desktop browser). Files live under
// <StateDir>/webpush/: vapid.key (PKCS#8, 0600) and subscriptions.json.
type pushStore struct {
	mu      sync.Mutex
	dir     string
	key     *webpush.Key
	subs    map[string]webpush.Subscription
	sentAt  map[string]time.Time // dedupe key → last push time
	client  *http.Client
	subject string
}

func newPushStore(dir string) *pushStore {
	p := &pushStore{
		dir:     dir,
		subs:    map[string]webpush.Subscription{},
		sentAt:  map[string]time.Time{},
		client:  &http.Client{Timeout: 20 * time.Second},
		subject: "mailto:simgate@example.com",
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		log.Printf("webpush: state dir: %v", err)
		return p
	}
	if k, err := webpush.LoadOrCreateKey(filepath.Join(dir, "vapid.key")); err == nil {
		p.key = k
	} else {
		log.Printf("webpush: vapid key: %v", err)
	}
	if b, err := os.ReadFile(filepath.Join(dir, "subscriptions.json")); err == nil {
		var m map[string]webpush.Subscription
		if json.Unmarshal(b, &m) == nil {
			for k, v := range m {
				p.subs[k] = v
			}
		}
	}
	return p
}

func (p *pushStore) saveLocked() {
	b, err := json.MarshalIndent(p.subs, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(filepath.Join(p.dir, "subscriptions.json"), b, 0o600)
}

func (p *pushStore) count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.subs)
}

func (p *pushStore) add(sub webpush.Subscription) error {
	if sub.Endpoint == "" || sub.Keys.P256dh == "" || sub.Keys.Auth == "" {
		return fmt.Errorf("订阅信息不完整")
	}
	u, err := url.Parse(sub.Endpoint)
	if err != nil || u.Scheme != "https" || u.Host == "" {
		return fmt.Errorf("订阅 endpoint 必须是 https 地址")
	}
	if _, err := webpush.DecodeKey(sub.Keys.P256dh); err != nil {
		return fmt.Errorf("p256dh 无效")
	}
	if _, err := webpush.DecodeKey(sub.Keys.Auth); err != nil {
		return fmt.Errorf("auth 无效")
	}
	p.mu.Lock()
	p.subs[sub.Endpoint] = sub
	p.saveLocked()
	p.mu.Unlock()
	return nil
}

func (p *pushStore) remove(endpoint string) {
	p.mu.Lock()
	delete(p.subs, endpoint)
	p.saveLocked()
	p.mu.Unlock()
}

// dedupe returns true the first time key is seen within window.
func (p *pushStore) dedupe(key string, window time.Duration) bool {
	now := time.Now()
	p.mu.Lock()
	defer p.mu.Unlock()
	if t, ok := p.sentAt[key]; ok && now.Sub(t) < window {
		return true
	}
	p.sentAt[key] = now
	if len(p.sentAt) > 200 {
		for k, t := range p.sentAt {
			if now.Sub(t) > 10*time.Minute {
				delete(p.sentAt, k)
			}
		}
	}
	return false
}

// send delivers payload to every subscription and returns how many were
// accepted; 404/410 subscriptions are dropped (gone for good).
func (p *pushStore) send(ctx context.Context, payload []byte, ttl int) (sent int, errs []string) {
	p.mu.Lock()
	key := p.key
	subs := make([]webpush.Subscription, 0, len(p.subs))
	for _, s := range p.subs {
		subs = append(subs, s)
	}
	p.mu.Unlock()
	if key == nil {
		return 0, []string{"VAPID 密钥不可用"}
	}
	for _, s := range subs {
		res, err := key.Send(ctx, p.client, s, payload, ttl, p.subject)
		if err != nil {
			if res.Status == http.StatusNotFound || res.Status == http.StatusGone {
				p.remove(s.Endpoint)
			}
			errs = append(errs, fmt.Sprintf("%s: %v", endpointHost(s.Endpoint), err))
			continue
		}
		sent++
	}
	return sent, errs
}

func endpointHost(ep string) string {
	if u, err := url.Parse(ep); err == nil && u.Host != "" {
		return u.Host
	}
	return "?"
}

// ---------------------------------------------------------------- HTTP API

func (s *Server) handlePushKey(w http.ResponseWriter, r *http.Request, c *Client) {
	if s.push == nil || s.push.key == nil {
		writeErr(w, http.StatusInternalServerError, "Web Push 未初始化")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"key": s.push.key.Public(), "subs": s.push.count()})
}

func (s *Server) handlePushSubscribe(w http.ResponseWriter, r *http.Request, c *Client) {
	if s.push == nil {
		writeErr(w, http.StatusInternalServerError, "Web Push 未初始化")
		return
	}
	var sub webpush.Subscription
	if err := decodeJSON(r, &sub); err != nil {
		writeErr(w, http.StatusBadRequest, "订阅数据无效")
		return
	}
	if err := s.push.add(sub); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	s.diagf("push subscribe by %s host=%s (subs=%d)", c.Name, endpointHost(sub.Endpoint), s.push.count())
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "subs": s.push.count()})
}

func (s *Server) handlePushUnsubscribe(w http.ResponseWriter, r *http.Request, c *Client) {
	if s.push == nil {
		writeErr(w, http.StatusInternalServerError, "Web Push 未初始化")
		return
	}
	var req struct {
		Endpoint string `json:"endpoint"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Endpoint == "" {
		writeErr(w, http.StatusBadRequest, "需要 endpoint")
		return
	}
	s.push.remove(req.Endpoint)
	s.diagf("push unsubscribe by %s (subs=%d)", c.Name, s.push.count())
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "subs": s.push.count()})
}

func (s *Server) handlePushTest(w http.ResponseWriter, r *http.Request, c *Client) {
	if s.push == nil {
		writeErr(w, http.StatusInternalServerError, "Web Push 未初始化")
		return
	}
	payload, _ := json.Marshal(map[string]any{
		"title": "SIMGate 测试通知",
		"body":  s.DeviceName() + " · Web Push 已接通",
		"tag":   "test",
	})
	sent, errs := s.push.send(r.Context(), payload, 300)
	s.diagf("push test by %s sent=%d failed=%d", c.Name, sent, len(errs))
	if errs == nil {
		errs = []string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": len(errs) == 0, "sent": sent, "errors": errs, "subs": s.push.count()})
}

// pushIncomingCall sends a Web Push notification for a ringing incoming call.
// Callers: fanout(). Runs asynchronously with a bounded timeout.
func (s *Server) pushIncomingCall(call *modem.Call) {
	if s.push == nil || s.push.count() == 0 || call == nil {
		return
	}
	id := call.ID
	if s.push.dedupe("call:"+id, 60*time.Second) {
		return
	}
	num := call.Number
	title := "来电"
	if num != "" {
		title = "来电 · " + num
	}
	payload, _ := json.Marshal(map[string]any{
		"type":  "call",
		"title": title,
		"body":  s.DeviceName() + " · 点开接听",
		"tag":   "call-" + id,
		"url":   "./?call=" + url.QueryEscape(id),
		"call":  id,
	})
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		sent, errs := s.push.send(ctx, payload, 120)
		if len(errs) > 0 {
			s.diagf("push call %s sent=%d failed=%d: %v", id, sent, len(errs), errs)
		} else {
			s.diagf("push call %s sent=%d", id, sent)
		}
	}()
}
