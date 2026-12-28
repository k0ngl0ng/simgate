package server

import (
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Pairing brute-force protection (P0-3). A pairing window is a 6-digit code
// valid for a couple of minutes; without limits, a LAN (or relay-reachable)
// attacker could enumerate the 10^6 space. Limits:
//
//   - per source IP: 5 attempts / minute, 10 wrong codes -> locked 5 minutes
//   - globally:      20 attempts / minute, 30 wrong codes -> locked 5 minutes
//
// Every attempt spends budget (even when the window is closed), so probing
// cannot be used to discover whether a code is active without cost.
const (
	pairWindowSeconds = 60
	pairPerIPMax      = 5
	pairGlobalMax     = 20
	pairIPFailMax     = 10
	pairGlobalFailMax = 30
	pairLockSeconds   = 300
)

type pairLimiter struct {
	mu         sync.Mutex
	now        func() time.Time
	attempts   map[string][]time.Time
	global     []time.Time
	fails      map[string]int
	globalFail int
	locked     map[string]time.Time
	globalLock time.Time
}

func newPairLimiter() *pairLimiter {
	return &pairLimiter{
		now:      time.Now,
		attempts: map[string][]time.Time{},
		fails:    map[string]int{},
		locked:   map[string]time.Time{},
	}
}

func (l *pairLimiter) currentTime() time.Time {
	if l.now != nil {
		return l.now()
	}
	return time.Now()
}

func pruneTimes(ts []time.Time, now time.Time, window time.Duration) []time.Time {
	cut := now.Add(-window)
	i := 0
	for i < len(ts) && !ts[i].After(cut) {
		i++
	}
	return ts[i:]
}

// allow reports whether an attempt from ip may proceed. When denied it also
// returns how long the caller should wait and a short reason for the diag log.
func (l *pairLimiter) allow(ip string) (ok bool, retry time.Duration, reason string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.currentTime()
	if until, has := l.locked[ip]; has {
		if until.After(now) {
			return false, until.Sub(now), "ip locked after too many wrong codes"
		}
		delete(l.locked, ip)
		delete(l.fails, ip)
	}
	if l.globalLock.After(now) {
		return false, l.globalLock.Sub(now), "global lock after too many wrong codes"
	}
	win := pairWindowSeconds * time.Second
	l.attempts[ip] = pruneTimes(l.attempts[ip], now, win)
	l.global = pruneTimes(l.global, now, win)
	if n := len(l.attempts[ip]); n >= pairPerIPMax {
		return false, l.attempts[ip][0].Add(win).Sub(now), "per-ip limit"
	}
	if n := len(l.global); n >= pairGlobalMax {
		return false, l.global[0].Add(win).Sub(now), "global limit"
	}
	return true, 0, ""
}

// recordAttempt spends one attempt for ip.
func (l *pairLimiter) recordAttempt(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.currentTime()
	l.attempts[ip] = append(l.attempts[ip], now)
	l.global = append(l.global, now)
	// Bound map growth from spoofed/dispersed source addresses.
	if len(l.attempts) > 512 {
		for k, v := range l.attempts {
			v = pruneTimes(v, now, pairWindowSeconds*time.Second)
			if len(v) == 0 {
				delete(l.attempts, k)
			} else {
				l.attempts[k] = v
			}
		}
	}
}

// recordResult accounts for the verification outcome (success resets both the
// per-IP and global failure counters).
func (l *pairLimiter) recordResult(ip string, success bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.currentTime()
	if success {
		delete(l.fails, ip)
		delete(l.locked, ip)
		l.globalFail = 0
		return
	}
	l.fails[ip]++
	l.globalFail++
	if l.fails[ip] >= pairIPFailMax {
		l.locked[ip] = now.Add(pairLockSeconds * time.Second)
		l.fails[ip] = 0
	}
	if l.globalFail >= pairGlobalFailMax {
		l.globalLock = now.Add(pairLockSeconds * time.Second)
		l.globalFail = 0
	}
}

// reset clears all counters (used after a successful pairing and in tests).
func (l *pairLimiter) reset() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.attempts = map[string][]time.Time{}
	l.global = nil
	l.fails = map[string]int{}
	l.globalFail = 0
	l.locked = map[string]time.Time{}
	l.globalLock = time.Time{}
}

// clientIP extracts the source address for rate limiting. X-Forwarded-For is
// only honoured when the TCP peer is loopback (the relay proxies requests to
// 127.0.0.1), so direct LAN clients cannot spoof their way around the limit.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	ip := net.ParseIP(strings.TrimSpace(host))
	if ip != nil && ip.IsLoopback() {
		if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
			first := strings.TrimSpace(strings.Split(xff, ",")[0])
			if p := net.ParseIP(first); p != nil {
				return p.String()
			}
		}
	}
	if ip != nil {
		return ip.String()
	}
	return host
}
