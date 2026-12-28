package modem

import (
	"context"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
)

// ATConfig configures the serial AT backend.
type ATConfig struct {
	Device     string // e.g. /dev/ttyUSB2 or /dev/ttyS3
	Baud       int    // default 115200
	AudioIn    string // arecord device, empty disables audio
	AudioOut   string // aplay device, empty disables audio
	SampleRate int    // 8000 default
}

// AT is a generic AT-command backend. It uses text-mode SMS (AT+CMGF=1) with
// UCS2 charset when the module supports it, and AT+CLCC polling for calls.
type AT struct {
	cfg    ATConfig
	p      *atPort
	events chan Event
	done   chan struct{}
	once   sync.Once

	mu     sync.Mutex
	sms    []SMS
	seen   map[string]bool
	calls  map[string]*Call
	status Status
	ucs2   bool
}

// NewAT opens the serial device and initialises the modem for SMS/calls.
func NewAT(cfg ATConfig) (*AT, error) {
	if cfg.Device == "" {
		return nil, errors.New("at: device path is required")
	}
	if cfg.Baud == 0 {
		cfg.Baud = 115200
	}
	rw, err := openSerial(cfg.Device, cfg.Baud)
	if err != nil {
		return nil, fmt.Errorf("at: open %s: %w", cfg.Device, err)
	}
	a := &AT{
		cfg:    cfg,
		p:      newATPort(rw),
		events: make(chan Event, 64),
		done:   make(chan struct{}),
		seen:   map[string]bool{},
		calls:  map[string]*Call{},
		status: Status{Backend: "at", Present: true},
	}
	if _, err := a.p.roundTrip("AT", 2*time.Second, "OK"); err != nil {
		a.Close()
		return nil, fmt.Errorf("at: no response to AT: %w", err)
	}
	a.p.roundTrip("ATE0", 2*time.Second, "OK") // echo off
	if _, err := a.p.roundTrip(`AT+CSCS="UCS2"`, 2*time.Second, "OK"); err == nil {
		a.ucs2 = true
	}
	a.p.roundTrip("AT+CMGF=1", 2*time.Second, "OK") // text mode
	a.p.roundTrip("AT+CNMI=2,1,0,0,0", 2*time.Second, "OK")

	go a.pollLoop()
	return a, nil
}

func (a *AT) Name() string { return "at" }

func (a *AT) emit(ev Event) {
	select {
	case a.events <- ev:
	default:
	}
}

// ---------------------------------------------------------------- AT port

type atPort struct {
	rw    io.ReadWriteCloser
	mu    sync.Mutex
	wmu   sync.Mutex
	cmdMu sync.Mutex
	buf   []byte
}

func newATPort(rw io.ReadWriteCloser) *atPort {
	p := &atPort{rw: rw}
	go func() {
		b := make([]byte, 512)
		for {
			n, err := rw.Read(b)
			if n > 0 {
				p.mu.Lock()
				p.buf = append(p.buf, b[:n]...)
				p.mu.Unlock()
			}
			if err != nil {
				return
			}
		}
	}()
	return p
}

func (p *atPort) take() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	s := string(p.buf)
	p.buf = p.buf[:0]
	return s
}

func (p *atPort) write(b []byte) error {
	p.wmu.Lock()
	defer p.wmu.Unlock()
	_, err := p.rw.Write(b)
	return err
}

// expect waits until one of want appears in the response, or an error token.
func (p *atPort) expect(want []string, timeout time.Duration) (string, error) {
	deadline := time.Now().Add(timeout)
	var acc strings.Builder
	for time.Now().Before(deadline) {
		s := p.take()
		if s != "" {
			acc.WriteString(s)
		}
		cur := acc.String()
		if strings.Contains(cur, "ERROR") {
			return cur, errors.New(strings.TrimSpace(lastLine(cur)))
		}
		for _, w := range want {
			if strings.Contains(cur, w) {
				return cur, nil
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	return acc.String(), fmt.Errorf("at timeout waiting for %v", want)
}

func (p *atPort) roundTrip(cmd string, timeout time.Duration, want ...string) (string, error) {
	p.cmdMu.Lock()
	defer p.cmdMu.Unlock()
	p.take() // drain stale URCs / echoes
	if err := p.write([]byte(cmd + "\r")); err != nil {
		return "", err
	}
	return p.expect(want, timeout)
}

func lastLine(s string) string {
	lines := strings.Split(strings.TrimRight(s, "\r\n"), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		l := strings.TrimSpace(lines[i])
		if l != "" {
			return l
		}
	}
	return ""
}

// ---------------------------------------------------------------- polling

func (a *AT) pollLoop() {
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	n := 0
	for {
		select {
		case <-a.done:
			return
		case <-t.C:
			n++
			a.pollCalls()
			if n%3 == 0 {
				a.pollSMS()
			}
			if n%5 == 0 {
				a.pollStatus()
			}
		}
	}
}

func (a *AT) pollStatus() {
	st := Status{Backend: "at", Present: true}
	if out, err := a.p.roundTrip("AT+CSQ", 2*time.Second, "OK"); err == nil {
		if m := regexp.MustCompile(`\+CSQ:\s*(\d+)`).FindStringSubmatch(out); m != nil {
			if rssi, _ := strconv.Atoi(m[1]); rssi >= 0 && rssi <= 31 {
				st.Signal = rssi * 5 / 31
			}
		}
	} else {
		st.Error = err.Error()
	}
	if out, err := a.p.roundTrip("AT+CREG?", 2*time.Second, "OK"); err == nil {
		if m := regexp.MustCompile(`\+CREG:\s*\d+,(\d+)`).FindStringSubmatch(out); m != nil {
			st.Registered = m[1] == "1" || m[1] == "5"
		}
	}
	if out, err := a.p.roundTrip("AT+COPS?", 2*time.Second, "OK"); err == nil {
		if m := regexp.MustCompile(`\+COPS:\s*\d+,\d+,"([^"]*)"`).FindStringSubmatch(out); m != nil {
			st.Operator = m[1]
		}
	}
	if out, err := a.p.roundTrip("AT+CGMM", 2*time.Second, "OK"); err == nil {
		for _, l := range strings.Split(out, "\n") {
			l = strings.TrimSpace(l)
			if l != "" && !strings.EqualFold(l, "OK") && !strings.HasPrefix(l, "AT") {
				st.Model = l
				break
			}
		}
	}
	if out, err := a.p.roundTrip("AT+CGSN", 2*time.Second, "OK"); err == nil {
		if m := regexp.MustCompile(`\b\d{14,16}\b`).FindString(out); m != "" {
			st.IMEI = m
		}
	}
	a.mu.Lock()
	prev := a.status
	a.status = st
	a.mu.Unlock()
	if prev.Registered != st.Registered || prev.Operator != st.Operator || prev.Signal != st.Signal {
		s := st
		a.emit(Event{Type: "status", Status: &s})
	}
}

func (a *AT) Status(ctx context.Context) (Status, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.status, nil
}

func (a *AT) pollCalls() {
	out, err := a.p.roundTrip("AT+CLCC", 2*time.Second, "OK")
	if err != nil {
		return
	}
	active := map[string]*Call{}
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "+CLCC:") {
			continue
		}
		f := splitATFields(strings.TrimSpace(strings.TrimPrefix(line, "+CLCC:")))
		if len(f) < 6 {
			continue
		}
		idx := f[0]
		id := "at-" + idx
		dir := "out"
		if f[1] == "1" {
			dir = "in"
		}
		state := "active"
		switch f[2] {
		case "0":
			state = "active"
		case "1":
			state = "held"
		case "2":
			state = "dialing"
		case "3":
			state = "alerting"
		case "4", "5":
			state = "ringing"
		}
		num := strings.Trim(f[5], `"`)
		c := &Call{ID: id, Number: num, Dir: dir, State: state, StartedAt: time.Now()}
		active[id] = c
	}
	a.mu.Lock()
	var changed []Call
	ended := []Call{}
	for id, c := range active {
		old := a.calls[id]
		if old == nil || old.State != c.State {
			if old != nil {
				c.StartedAt = old.StartedAt
			}
			a.calls[id] = c
			changed = append(changed, *c)
		}
	}
	for id, old := range a.calls {
		if _, ok := active[id]; !ok {
			old.State = "ended"
			ended = append(ended, *old)
			delete(a.calls, id)
		}
	}
	a.mu.Unlock()
	for i := range changed {
		c := changed[i]
		a.emit(Event{Type: "call.update", Call: &c})
	}
	for i := range ended {
		c := ended[i]
		a.emit(Event{Type: "call.update", Call: &c})
	}
}

func (a *AT) ActiveCalls(ctx context.Context) ([]Call, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	out := make([]Call, 0, len(a.calls))
	for _, c := range a.calls {
		out = append(out, *c)
	}
	return out, nil
}

func (a *AT) Dial(ctx context.Context, number string) (Call, error) {
	if number == "" {
		return Call{}, errors.New("at: number is required")
	}
	clean := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' || r == '+' || r == '*' || r == '#' {
			return r
		}
		return -1
	}, number)
	if clean == "" {
		return Call{}, errors.New("at: invalid number")
	}
	if _, err := a.p.roundTrip("ATD"+clean+";", 15*time.Second, "OK"); err != nil {
		return Call{}, err
	}
	c := Call{ID: "at-dialing", Number: clean, Dir: "out", State: "dialing", StartedAt: time.Now()}
	a.mu.Lock()
	a.calls[c.ID] = &c
	a.mu.Unlock()
	a.emit(Event{Type: "call.update", Call: &c})
	go func() { time.Sleep(500 * time.Millisecond); a.pollCalls() }()
	return c, nil
}

func (a *AT) Answer(ctx context.Context, id string) error {
	if _, err := a.p.roundTrip("ATA", 10*time.Second, "OK"); err != nil {
		return err
	}
	go func() { time.Sleep(300 * time.Millisecond); a.pollCalls() }()
	return nil
}

func (a *AT) Hangup(ctx context.Context, id string) error {
	if _, err := a.p.roundTrip("ATH", 10*time.Second, "OK"); err != nil {
		return err
	}
	go func() { time.Sleep(300 * time.Millisecond); a.pollCalls() }()
	return nil
}

// SendDTMF sends a DTMF tone with the 3GPP AT+VTS command.
func (a *AT) SendDTMF(ctx context.Context, id, digit string) error {
	if len(digit) != 1 || !strings.Contains("0123456789*#", digit) {
		return errors.New("at: invalid DTMF digit")
	}
	_, err := a.p.roundTrip("AT+VTS=\""+digit+"\"", 5*time.Second, "OK")
	return err
}

// Hold parks the active call (3GPP AT+CHLD=2).
func (a *AT) Hold(ctx context.Context, id string) error {
	if _, err := a.p.roundTrip("AT+CHLD=2", 5*time.Second, "OK"); err != nil {
		return fmt.Errorf("at: hold: %w", err)
	}
	go func() { time.Sleep(300 * time.Millisecond); a.pollCalls() }()
	return nil
}

// Resume retrieves the held call (3GPP AT+CHLD=1).
func (a *AT) Resume(ctx context.Context, id string) error {
	if _, err := a.p.roundTrip("AT+CHLD=1", 5*time.Second, "OK"); err != nil {
		return fmt.Errorf("at: resume: %w", err)
	}
	go func() { time.Sleep(300 * time.Millisecond); a.pollCalls() }()
	return nil
}

// ---------------------------------------------------------------- SMS

func (a *AT) ListSMS(ctx context.Context) ([]SMS, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	out := make([]SMS, len(a.sms))
	copy(out, a.sms)
	return out, nil
}

func (a *AT) pollSMS() {
	out, err := a.p.roundTrip(`AT+CMGL="ALL"`, 5*time.Second, "OK")
	if err != nil {
		return
	}
	msgs := parseCMGL(out, a.ucs2)
	a.mu.Lock()
	var fresh []SMS
	for _, s := range msgs {
		key := s.Dir + "|" + s.Peer + "|" + s.Text + "|" + s.TS.Format(time.RFC3339)
		if a.seen[key] {
			continue
		}
		a.seen[key] = true
		a.sms = append(a.sms, s)
		fresh = append(fresh, s)
	}
	a.mu.Unlock()
	for i := range fresh {
		s := fresh[i]
		a.emit(Event{Type: "sms.new", SMS: &s})
	}
}

func (a *AT) SendSMS(ctx context.Context, to, text string) (SMS, error) {
	if to == "" || text == "" {
		return SMS{}, errors.New("at: recipient and text are required")
	}
	payload := text
	if a.ucs2 {
		payload = encodeUCS2Hex(text)
	}
	a.p.cmdMu.Lock()
	a.p.take()
	if err := a.p.write([]byte(fmt.Sprintf(`AT+CMGS="%s"`+"\r", to))); err != nil {
		a.p.cmdMu.Unlock()
		return SMS{}, err
	}
	if _, err := a.p.expect([]string{">"}, 8*time.Second); err != nil {
		a.p.cmdMu.Unlock()
		return SMS{}, err
	}
	if err := a.p.write([]byte(payload + "\x1a")); err != nil {
		a.p.cmdMu.Unlock()
		return SMS{}, err
	}
	out, err := a.p.expect([]string{"OK", "+CMGS:"}, 45*time.Second)
	a.p.cmdMu.Unlock()
	if err != nil {
		return SMS{}, fmt.Errorf("at: send sms: %w (%s)", err, strings.TrimSpace(out))
	}
	s := SMS{ID: "local-" + strconv.FormatInt(time.Now().Unix(), 10), Dir: "out", Peer: to, Text: text, TS: time.Now(), Status: "sent"}
	a.mu.Lock()
	a.sms = append(a.sms, s)
	a.mu.Unlock()
	a.emit(Event{Type: "sms.new", SMS: &s})
	return s, nil
}

// DeleteSMS removes a message: module-side records ("at-<idx>") go through
// AT+CMGD, locally synthesised records ("local-…") only leave the cache.
func (a *AT) DeleteSMS(ctx context.Context, id string) error {
	if strings.HasPrefix(id, "at-") {
		idx := strings.TrimPrefix(id, "at-")
		if idx == "" || strings.IndexFunc(idx, func(r rune) bool { return r < '0' || r > '9' }) >= 0 {
			return errors.New("at: invalid sms id")
		}
		if _, err := a.p.roundTrip("AT+CMGD="+idx, 10*time.Second, "OK"); err != nil {
			return fmt.Errorf("at: delete sms: %w", err)
		}
	}
	a.mu.Lock()
	removed := false
	for i, s := range a.sms {
		if s.ID == id {
			a.sms = append(a.sms[:i], a.sms[i+1:]...)
			removed = true
			break
		}
	}
	a.mu.Unlock()
	if !removed {
		return ErrNotFound
	}
	return nil
}

// parseCMGL parses the response of AT+CMGL="ALL" in text mode.
func parseCMGL(out string, ucs2 bool) []SMS {
	var res []SMS
	lines := strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n")
	for i := 0; i < len(lines); i++ {
		line := strings.TrimSpace(lines[i])
		if !strings.HasPrefix(line, "+CMGL:") {
			continue
		}
		f := splitATFields(strings.TrimSpace(strings.TrimPrefix(line, "+CMGL:")))
		if len(f) < 3 {
			continue
		}
		idx, stat, oa := f[0], strings.Trim(f[1], `"`), strings.Trim(f[2], `"`)
		scts := ""
		if len(f) >= 5 {
			scts = strings.Trim(f[4], `"`)
		}
		// body may be on the next line(s) until the next +CMGL or OK.
		body := ""
		if i+1 < len(lines) {
			body = strings.TrimSpace(lines[i+1])
		}
		if ucs2 {
			if d, ok := decodeUCS2Hex(body); ok {
				body = d
			}
		}
		peer := oa
		if ucs2 {
			if d, ok := decodeUCS2Hex(oa); ok && d != "" {
				peer = d
			}
		}
		dir := "in"
		read := true
		status := ""
		switch stat {
		case "REC UNREAD":
			dir, read = "in", false
		case "REC READ":
			dir, read = "in", true
		case "STO SENT":
			dir, read, status = "out", true, "sent"
		case "STO UNSENT":
			dir, read, status = "out", true, "pending"
		case "STO FAILED":
			dir, read, status = "out", true, "failed"
		}
		s := SMS{ID: "at-" + idx, Dir: dir, Peer: peer, Text: body, Read: read, Status: status}
		if t, ok := parseSCTS(scts); ok {
			s.TS = t
		} else {
			s.TS = time.Now()
		}
		res = append(res, s)
	}
	return res
}

// parseSCTS parses a GSM service-centre timestamp: "yy/MM/dd,hh:mm:ss±zz"
// where zz is the timezone offset in quarters of an hour.
func parseSCTS(s string) (time.Time, bool) {
	s = strings.TrimSpace(s)
	idx := strings.LastIndexAny(s, "+-")
	if idx <= 0 {
		return time.Time{}, false
	}
	sign := 1
	if s[idx] == '-' {
		sign = -1
	}
	tz := s[idx+1:]
	t, err := time.Parse("06/01/02,15:04:05", strings.TrimSpace(s[:idx]))
	if err != nil {
		return time.Time{}, false
	}
	if q, err := strconv.Atoi(tz); err == nil {
		t = t.Add(-time.Duration(sign*q) * 15 * time.Minute)
	}
	return t, true
}

// splitATFields splits a comma separated list, honouring double quotes.
func splitATFields(s string) []string {
	var out []string
	var cur strings.Builder
	inQ := false
	for _, r := range s {
		switch {
		case r == '"':
			inQ = !inQ
			cur.WriteRune(r)
		case r == ',' && !inQ:
			out = append(out, strings.TrimSpace(cur.String()))
			cur.Reset()
		default:
			cur.WriteRune(r)
		}
	}
	out = append(out, strings.TrimSpace(cur.String()))
	return out
}

func isHexStr(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return false
		}
	}
	return true
}

func encodeUCS2Hex(s string) string {
	u := utf16.Encode([]rune(s))
	var b strings.Builder
	for _, v := range u {
		fmt.Fprintf(&b, "%04X", v)
	}
	return b.String()
}

func decodeUCS2Hex(s string) (string, bool) {
	s = strings.TrimSpace(s)
	if len(s) == 0 || len(s)%4 != 0 || !isHexStr(s) {
		return "", false
	}
	u := make([]uint16, 0, len(s)/4)
	for i := 0; i < len(s); i += 4 {
		v, err := strconv.ParseUint(s[i:i+4], 16, 16)
		if err != nil {
			return "", false
		}
		u = append(u, uint16(v))
	}
	return string(utf16.Decode(u)), true
}

func (a *AT) Events() <-chan Event { return a.events }

func (a *AT) Close() error {
	var err error
	a.once.Do(func() {
		close(a.done)
		err = a.p.rw.Close()
		if a.p != nil {
			// closing the reader goroutine happens via Read error
		}
	})
	return err
}
