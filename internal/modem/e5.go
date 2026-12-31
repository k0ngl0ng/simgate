package modem

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// E5 is the backend for the Changxing-60 / E5 OpenWrt images. It does not talk
// to the baseband directly: on this platform ModemManager owns the AT channel
// and opening /dev/wwan0at0 behind its back splits replies and can make the
// baseband's PS task assert ("The queue was full"). Everything therefore goes
// through the owner processes the vendor firmware already provides:
//
//	mmcli -K / mmcli -J   ModemManager state, calls, voice call control
//	/usr/libexec/e5-sms   dual-SIM SMS inbox and PDU submission (E5SMS)
//	e5-voice-native       call audio routing (kept running by the firmware)
//
// e5-sms itself is serialised by its own lock file and internally contends for
// ModemManager's port, so calls to it never hold this backend's mmcli mutex.
type E5 struct {
	events chan Event
	closed chan struct{}
	once   sync.Once

	// mmMu serialises mmcli invocations; two concurrent mmcli calls can race
	// on the modem and on the AT owner's pacing.
	mmMu sync.Mutex

	pollSMSInterval      time.Duration
	pollCallInterval     time.Duration
	pollLiveCallInterval time.Duration

	mu        sync.Mutex
	knownSMS  map[string]bool
	smsSeeded bool
	lastCalls map[string]Call
	firstSeen map[string]time.Time
	// deadCalls remembers call objects ModemManager reported as terminated;
	// MM keeps every call of the boot session in --voice-list-calls and each
	// mmcli query costs a process spawn, so they are never queried again.
	deadCalls map[string]bool
}

const (
	e5SMSBin     = "/usr/libexec/e5-sms"
	e5CallPrefix = "/org/freedesktop/ModemManager1/Call/"
)

// NewE5 builds the backend and starts the event polling loop.
func NewE5() *E5 {
	e := &E5{
		events:               make(chan Event, 64),
		closed:               make(chan struct{}),
		pollSMSInterval:      4 * time.Second,
		pollCallInterval:     2 * time.Second,
		pollLiveCallInterval: 300 * time.Millisecond,
		knownSMS:             map[string]bool{},
		lastCalls:            map[string]Call{},
		firstSeen:            map[string]time.Time{},
		deadCalls:            map[string]bool{},
	}
	go e.pollLoop()
	return e
}

func (e *E5) Name() string { return "e5" }

func (e *E5) emit(ev Event) {
	select {
	case e.events <- ev:
	default:
	}
}

// runCmd executes a program and returns stdout; stderr (or the error text)
// becomes the error message. No shell is involved, so arguments are never
// re-parsed.
func runCmd(ctx context.Context, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return string(out), errors.New(msg)
	}
	return string(out), nil
}

// detach keeps a control operation running if the HTTP client drops its
// connection mid-command: killing mmcli or e5-sms halfway can leave a call or
// a partly submitted SMS behind. Each operation still gets its own timeout.
func detach(ctx context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.WithoutCancel(ctx), d)
}

// mm runs mmcli serialised with other mmcli users in this process.
func (e *E5) mm(ctx context.Context, args ...string) (string, error) {
	e.mmMu.Lock()
	defer e.mmMu.Unlock()
	return runCmd(ctx, "mmcli", args...)
}

// ---------------------------------------------------------------- status

// parseKV parses `mmcli -K` output ("key<padding>: value" lines). Keys never
// contain ':', values may.
func parseKV(s string) map[string]string {
	m := make(map[string]string, 64)
	for _, line := range strings.Split(s, "\n") {
		i := strings.IndexByte(line, ':')
		if i < 0 {
			continue
		}
		key := strings.TrimSpace(line[:i])
		val := strings.TrimSpace(line[i+1:])
		if key == "" {
			continue
		}
		m[key] = val
	}
	return m
}

// unescapeMM decodes the C-style escapes mmcli uses for non-ASCII bytes and
// control characters in key-value output (e.g. "\344\270\255" for 中).
func unescapeMM(s string) string {
	if !strings.ContainsRune(s, '\\') {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c != '\\' || i+1 >= len(s) {
			b.WriteByte(c)
			continue
		}
		n := s[i+1]
		if n >= '0' && n <= '7' && i+3 < len(s) {
			v := 0
			ok := true
			for j := 1; j <= 3; j++ {
				d := s[i+j]
				if d < '0' || d > '7' {
					ok = false
					break
				}
				v = v*8 + int(d-'0')
			}
			if ok {
				b.WriteByte(byte(v))
				i += 3
				continue
			}
		}
		switch n {
		case 'n':
			b.WriteByte('\n')
		case 't':
			b.WriteByte('\t')
		case 'r':
			b.WriteByte('\r')
		case '\\':
			b.WriteByte('\\')
		default:
			b.WriteByte(n)
		}
		i++
	}
	return b.String()
}

// signalBars maps ModemManager's 0..100 quality percentage to 0..5 bars.
func signalBars(pct int) int {
	if pct <= 0 {
		return 0
	}
	b := (pct + 10) / 20
	if b < 1 {
		b = 1
	}
	if b > 5 {
		b = 5
	}
	return b
}

// Status reports registration, operator, signal, number and IMEI from
// ModemManager's key-value output.
func (e *E5) Status(ctx context.Context) (Status, error) {
	ctx, cancel := detach(ctx, 6*time.Second)
	defer cancel()
	st := Status{Backend: "e5"}
	out, err := e.mm(ctx, "-K", "-m", "any", "--timeout=4")
	if err != nil {
		st.Error = err.Error()
		return st, nil
	}
	kv := parseKV(out)
	st.Present = kv["modem.dbus-path"] != ""
	state := kv["modem.generic.state"]
	st.Registered = state == "registered" || state == "connected"
	st.Operator = unescapeMM(kv["modem.3gpp.operator-name"])
	if st.Operator == "--" {
		st.Operator = ""
	}
	if pct, e2 := strconv.Atoi(kv["modem.generic.signal-quality.value"]); e2 == nil {
		st.Signal = signalBars(pct)
	}
	if v := kv["modem.generic.own-numbers.value[1]"]; v != "" && v != "--" {
		st.Number = v
	}
	if v := kv["modem.generic.equipment-identifier"]; v != "" && v != "--" {
		st.IMEI = v
	}
	if v := kv["modem.generic.model"]; v != "" && v != "--" {
		st.Model = v
	}
	if st.Present && state == "" {
		st.Error = "modem state unavailable"
	}
	return st, nil
}

// ---------------------------------------------------------------- SMS

type e5SMSRecord struct {
	ID        json.Number `json:"id"`
	Card      int         `json:"card"`
	Sim       string      `json:"sim"`
	Number    string      `json:"number"`
	Text      string      `json:"text"`
	Time      string      `json:"time"`
	State     string      `json:"state"`
	Direction string      `json:"direction"`
	Unread    bool        `json:"unread"`
}

type e5SIMNow struct {
	Card     *int   `json:"card"`
	Name     string `json:"name"`
	Operator string `json:"operator"`
	State    string `json:"state"`
}

type e5SlotState struct {
	OK      bool   `json:"ok"`
	Present bool   `json:"present"`
	Error   string `json:"error"`
}

type e5SMSList struct {
	Messages []e5SMSRecord          `json:"messages"`
	Error    string                 `json:"error"`
	SIM      *e5SIMNow              `json:"sim"`
	DualSIM  bool                   `json:"dual_sim"`
	Slots    map[string]e5SlotState `json:"slots"`
}

func e5ToSMS(r e5SMSRecord) SMS {
	dir := r.Direction
	if dir != "out" {
		dir = "in"
	}
	s := SMS{ID: r.ID.String(), Dir: dir, Peer: r.Number, Text: r.Text}
	if r.Sim != "" {
		card := r.Card
		s.Card = &card
		s.Sim = r.Sim
	}
	if t, err := time.Parse(time.RFC3339, r.Time); err == nil {
		s.TS = t
	} else {
		s.TS = time.Time{}
	}
	if dir == "in" {
		s.Read = !r.Unread
	} else {
		s.Read = true
		switch r.State {
		case "sent", "delivered", "submitted":
			s.Status = "sent"
		case "failed":
			s.Status = "failed"
		default:
			s.Status = r.State
		}
	}
	return s
}

// ListSMS reads the persisted dual-SIM inbox and outgoing history.
func (e *E5) ListSMS(ctx context.Context) ([]SMS, error) {
	ctx, cancel := detach(ctx, 10*time.Second)
	defer cancel()
	out, err := runCmd(ctx, e5SMSBin, "list")
	var j e5SMSList
	if jerr := json.Unmarshal([]byte(out), &j); jerr != nil {
		if err != nil {
			return nil, fmt.Errorf("e5-sms list: %w", err)
		}
		return nil, fmt.Errorf("e5-sms list: %w", jerr)
	}
	if err != nil && j.Error == "" {
		return nil, fmt.Errorf("e5-sms list: %w", err)
	}
	if j.Error != "" {
		return nil, errors.New(j.Error)
	}
	res := make([]SMS, 0, len(j.Messages))
	for _, r := range j.Messages {
		res = append(res, e5ToSMS(r))
	}
	return res, nil
}

var e5NumberRE = regexp.MustCompile(`^\+?[0-9*#]{3,32}$`)

// normalizeDialNumber strips formatting copied from contacts or the clipboard
// (spaces, dashes, dots, parentheses) so "138 2559 2001" dials as
// "13825592001" instead of failing validation.
func normalizeDialNumber(number string) string {
	number = strings.TrimSpace(number)
	replacer := strings.NewReplacer(
		" ", "", "\t", "", "\u00a0", "", "\u3000", "",
		"-", "", "(", "", ")", "", ".", "",
	)
	return replacer.Replace(number)
}

// SendSMS submits text through e5-sms (Unisoc per-SIM PDU command E5SMS) on
// the active SIM card. The body goes through a temporary file so it is never
// quoted on a command line.
func (e *E5) SendSMS(ctx context.Context, to, text string) (SMS, error) {
	return e.sendSMS(ctx, to, text, nil)
}

// SendSMSOnCard submits through card (0|1) without switching the data card.
func (e *E5) SendSMSOnCard(ctx context.Context, to, text string, card int) (SMS, error) {
	if card != 0 && card != 1 {
		return SMS{}, errors.New("invalid SIM card (must be 0 or 1)")
	}
	return e.sendSMS(ctx, to, text, &card)
}

func (e *E5) sendSMS(ctx context.Context, to, text string, card *int) (SMS, error) {
	to = strings.TrimSpace(to)
	if to == "" || text == "" {
		return SMS{}, errors.New("recipient and text are required")
	}
	if len(text) > 8000 {
		return SMS{}, errors.New("message text is too long")
	}
	f, err := os.CreateTemp("", "simgate-sms-*.txt")
	if err != nil {
		return SMS{}, err
	}
	name := f.Name()
	defer os.Remove(name)
	// Preserve the body verbatim, including CRLF and leading/trailing spaces.
	if _, err := f.WriteString(text); err != nil {
		f.Close()
		return SMS{}, err
	}
	if err := f.Close(); err != nil {
		return SMS{}, err
	}

	sendCtx, cancel := detach(ctx, 5*time.Minute)
	defer cancel()
	args := []string{"send", to, name}
	if card != nil {
		args = append(args, strconv.Itoa(*card))
	}
	out, cerr := runCmd(sendCtx, e5SMSBin, args...)
	var r struct {
		OK    bool        `json:"ok"`
		ID    json.Number `json:"id"`
		Error string      `json:"error"`
		Sim   string      `json:"sim"`
		Card  *int        `json:"card"`
	}
	if jerr := json.Unmarshal([]byte(out), &r); jerr != nil {
		if cerr != nil {
			return SMS{}, fmt.Errorf("e5-sms send: %w", cerr)
		}
		return SMS{}, fmt.Errorf("e5-sms send: unexpected reply: %s", strings.TrimSpace(out))
	}
	if !r.OK {
		msg := r.Error
		if msg == "" {
			if cerr != nil {
				msg = cerr.Error()
			} else {
				msg = "send failed"
			}
		}
		return SMS{}, errors.New(msg)
	}
	sms := SMS{ID: r.ID.String(), Dir: "out", Peer: to, Text: text, TS: time.Now(), Read: true, Status: "sent"}
	if r.Sim != "" || r.Card != nil {
		c := 0
		if r.Card != nil {
			c = *r.Card
		} else if card != nil {
			c = *card
		}
		sms.Card = &c
		sms.Sim = r.Sim
		if sms.Sim == "" {
			sms.Sim = "SIM" + strconv.Itoa(c+1)
		}
	}
	return sms, nil
}

// SIMInfo reports the active data card and both slots' presence from e5-sms.
func (e *E5) SIMInfo(ctx context.Context) (SIMInfo, error) {
	ctx, cancel := detach(ctx, 10*time.Second)
	defer cancel()
	out, err := runCmd(ctx, e5SMSBin, "list")
	var j e5SMSList
	if jerr := json.Unmarshal([]byte(out), &j); jerr != nil {
		if err != nil {
			return SIMInfo{}, fmt.Errorf("e5-sms list: %w", err)
		}
		return SIMInfo{}, fmt.Errorf("e5-sms list: %w", jerr)
	}
	if err != nil && j.Error == "" {
		return SIMInfo{}, fmt.Errorf("e5-sms list: %w", err)
	}
	if j.Error != "" {
		return SIMInfo{}, errors.New(j.Error)
	}
	return parseE5SIMInfo(&j), nil
}

func parseE5SIMInfo(j *e5SMSList) SIMInfo {
	info := SIMInfo{DualSIM: j.DualSIM}
	if j.SIM != nil {
		if j.SIM.Card != nil && (*j.SIM.Card == 0 || *j.SIM.Card == 1) {
			info.Active = *j.SIM.Card
		}
		info.Operator = j.SIM.Operator
	}
	active := info.Active
	seen := map[int]bool{}
	for _, card := range []int{0, 1} {
		slot := SIMSlot{Card: card, Name: "SIM" + strconv.Itoa(card+1), Active: card == active}
		if card == active {
			slot.Operator = info.Operator
		}
		if st, ok := j.Slots[strconv.Itoa(card)]; ok {
			slot.Present = st.OK && st.Present
			seen[card] = true
		}
		info.Slots = append(info.Slots, slot)
	}
	if !seen[active] {
		// Older e5-sms without a slots map: only the active card is known.
		info.Slots[active].Present = true
		info.DualSIM = false
	}
	return info
}

// DeleteSMS asks the vendor SMS service to remove a stored record. The E5
// service ships `list`/`send`; `delete` is attempted and any unsupported-CLI
// reply is surfaced verbatim so the UI can say the module refused.
func (e *E5) DeleteSMS(ctx context.Context, id string) error {
	if id == "" || strings.IndexFunc(id, func(r rune) bool { return r < '0' || r > '9' }) >= 0 {
		return errors.New("invalid sms id")
	}
	ctx, cancel := detach(ctx, 15*time.Second)
	defer cancel()
	out, err := runCmd(ctx, e5SMSBin, "delete", id)
	if err != nil {
		if msg := strings.TrimSpace(out); msg != "" {
			return fmt.Errorf("e5-sms delete: %s", msg)
		}
		return fmt.Errorf("e5-sms delete: %w", err)
	}
	return nil
}

// ---------------------------------------------------------------- calls

func strVal(v any) string {
	switch t := v.(type) {
	case nil:
		return ""
	case string:
		return t
	case float64:
		return strconv.FormatFloat(t, 'f', -1, 64)
	case bool:
		return strconv.FormatBool(t)
	default:
		return fmt.Sprint(t)
	}
}

// findCallProps locates the property map inside `mmcli -J -o <call>` output,
// regardless of how the JSON nests it.
func findCallProps(v any) map[string]any {
	switch t := v.(type) {
	case map[string]any:
		if _, hasState := t["state"]; hasState {
			if _, hasNumber := t["number"]; hasNumber {
				return t
			}
			if _, hasDir := t["direction"]; hasDir {
				return t
			}
		}
		for _, x := range t {
			if m := findCallProps(x); m != nil {
				return m
			}
		}
	case []any:
		for _, x := range t {
			if m := findCallProps(x); m != nil {
				return m
			}
		}
	}
	return nil
}

func collectCallPaths(v any, out *[]string) {
	switch t := v.(type) {
	case map[string]any:
		for _, x := range t {
			collectCallPaths(x, out)
		}
	case []any:
		for _, x := range t {
			collectCallPaths(x, out)
		}
	case string:
		if strings.HasPrefix(t, e5CallPrefix) {
			*out = append(*out, t)
		}
	}
}

// mapMMCallState translates ModemManager voice call states to SIMGate's
// dialing | alerting | ringing | active | held | ended vocabulary.
// "" means "not a live call".
func mapMMCallState(s string) string {
	switch s {
	case "dialing":
		return "dialing"
	case "ringing-out", "alerting":
		return "alerting"
	case "ringing-in", "waiting":
		return "ringing"
	case "active":
		return "active"
	case "held":
		return "held"
	case "terminated":
		return "ended"
	}
	return ""
}

func e5CallID(id string) (string, bool) {
	id = strings.TrimPrefix(strings.TrimSpace(id), e5CallPrefix)
	if id == "" {
		return "", false
	}
	for _, r := range id {
		if r < '0' || r > '9' {
			return "", false
		}
	}
	return id, true
}

func (e *E5) callPaths(ctx context.Context) ([]string, error) {
	out, err := e.mm(ctx, "-J", "-m", "any", "--timeout=3", "--voice-list-calls")
	if err != nil {
		return nil, err
	}
	var raw any
	if err := json.Unmarshal([]byte(out), &raw); err != nil {
		return nil, fmt.Errorf("voice-list-calls: %w", err)
	}
	var paths []string
	collectCallPaths(raw, &paths)
	// De-duplicate while keeping order.
	seen := map[string]bool{}
	uniq := paths[:0]
	for _, p := range paths {
		if !seen[p] {
			seen[p] = true
			uniq = append(uniq, p)
		}
	}
	return uniq, nil
}

// queryCall reads one ModemManager call object.
//
//	ok=true          the call is live (state is one of dialing/alerting/ringing/active/held)
//	gone=true        ModemManager answered and the call is terminated/unknown: never poll it again
//	both false       mmcli failed or gave something unparseable: transient, retry later
func (e *E5) queryCall(ctx context.Context, path string) (call Call, gone, ok bool) {
	out, err := e.mm(ctx, "-J", "--timeout=2", "-o", path)
	if err != nil {
		return Call{}, false, false
	}
	var raw any
	if err := json.Unmarshal([]byte(out), &raw); err != nil {
		return Call{}, false, false
	}
	props := findCallProps(raw)
	if props == nil {
		return Call{}, false, false
	}
	state := mapMMCallState(strVal(props["state"]))
	if state == "" || state == "ended" {
		return Call{}, true, false
	}
	id := strings.TrimPrefix(path, e5CallPrefix)
	number := strVal(props["number"])
	if number == "--" {
		number = ""
	}
	dir := "out"
	if strVal(props["direction"]) == "incoming" {
		dir = "in"
	}
	e.mu.Lock()
	first, seen := e.firstSeen[id]
	if !seen {
		first = time.Now()
		e.firstSeen[id] = first
	}
	e.mu.Unlock()
	return Call{ID: id, Number: number, Dir: dir, State: state, StartedAt: first}, false, true
}

func (e *E5) getCall(ctx context.Context, path string) (Call, bool) {
	c, _, ok := e.queryCall(ctx, path)
	return c, ok
}

// voiceObserverCalls reads the live calls from the vendor voice observer's
// status.json (written on every ModemManager call change). It is the fast
// path for ActiveCalls: reading a small tmpfs file instead of spawning
// mmcli per call. ok is false when the observer is not available, in which
// case the caller falls back to querying ModemManager directly.
//
// This matters beyond speed: mmcli is serialised within the daemon and a
// call object costs ~0.35 s to query here, so ModemManager polling starved
// call.update events (especially right after a daemon restart, when every
// terminated call of the current boot had to be re-classified one by one)
// and a call that ended in that window kept its audio taps open.
func (e *E5) voiceObserverCalls() (calls []Call, ok bool) {
	st, err := readE5VoiceState()
	if err != nil || !st.ObserverReady {
		return nil, false
	}
	res := make([]Call, 0, len(st.Calls))
	for _, vc := range st.Calls {
		state := mapVoiceObserverState(vc.State)
		if state == "" || vc.ID == "" {
			continue
		}
		dir := "out"
		if vc.Direction == "incoming" {
			dir = "in"
		}
		number := vc.Number
		if number == "--" {
			number = ""
		}
		e.mu.Lock()
		first, seen := e.firstSeen[vc.ID]
		if !seen {
			first = time.Now()
			e.firstSeen[vc.ID] = first
		}
		e.mu.Unlock()
		res = append(res, Call{ID: vc.ID, Number: number, Dir: dir, State: state, StartedAt: first})
	}
	sort.Slice(res, func(i, j int) bool { return res[i].StartedAt.Before(res[j].StartedAt) })
	return res, true
}

// ActiveCalls lists the live calls, preferring the vendor voice observer's
// snapshot and falling back to ModemManager. In the fallback path, ended
// calls from earlier in the same boot are skipped via deadCalls so a long
// day of calls cannot slow every poll down to seconds.
func (e *E5) ActiveCalls(ctx context.Context) ([]Call, error) {
	if calls, ok := e.voiceObserverCalls(); ok {
		return calls, nil
	}
	ctx, cancel := detach(ctx, 10*time.Second)
	defer cancel()
	paths, err := e.callPaths(ctx)
	if err != nil {
		return nil, err
	}
	res := make([]Call, 0, 1)
	for _, p := range paths {
		e.mu.Lock()
		dead := e.deadCalls[p]
		e.mu.Unlock()
		if dead {
			continue
		}
		c, gone, ok := e.queryCall(ctx, p)
		if ok {
			res = append(res, c)
			continue
		}
		if gone {
			e.mu.Lock()
			e.deadCalls[p] = true
			delete(e.firstSeen, strings.TrimPrefix(p, e5CallPrefix))
			e.mu.Unlock()
		}
	}
	sort.Slice(res, func(i, j int) bool { return res[i].StartedAt.Before(res[j].StartedAt) })
	return res, nil
}

var e5CallIDRE = regexp.MustCompile(`/Call/(\d+)`)

// Dial creates a ModemManager voice call and starts it. A failed start is not
// retried: the call object may still exist and a retry would dial twice.
func (e *E5) Dial(ctx context.Context, number string) (Call, error) {
	ctx, cancel := detach(ctx, 25*time.Second)
	defer cancel()
	number = normalizeDialNumber(number)
	if !e5NumberRE.MatchString(number) {
		return Call{}, errors.New("invalid phone number")
	}
	out, err := e.mm(ctx, "-m", "any", "--timeout=5", "--voice-create-call=number="+number)
	if err != nil {
		return Call{}, fmt.Errorf("create call: %w", err)
	}
	m := e5CallIDRE.FindStringSubmatch(out)
	if m == nil {
		return Call{}, fmt.Errorf("modem did not return a call ID: %s", strings.TrimSpace(out))
	}
	id := m[1]
	if _, err := e.mm(ctx, "--timeout=15", "-o", e5CallPrefix+id, "--start"); err != nil {
		return Call{}, fmt.Errorf("start call: %w", err)
	}
	now := time.Now()
	e.mu.Lock()
	e.firstSeen[id] = now
	delete(e.deadCalls, e5CallPrefix+id)
	e.mu.Unlock()
	return Call{ID: id, Number: number, Dir: "out", State: "dialing", StartedAt: now}, nil
}

// Answer accepts a ringing call. Answering a call that already ended returns
// an error the caller can recognise ("通话已结束"); answering one that is
// already active is treated as success so double taps are harmless.
func (e *E5) Answer(ctx context.Context, id string) error {
	ctx, cancel := detach(ctx, 20*time.Second)
	defer cancel()
	cid, ok := e5CallID(id)
	if !ok {
		return errors.New("invalid call ID")
	}
	path := e5CallPrefix + cid
	if c, gone, alive := e.queryCall(ctx, path); gone {
		e.mu.Lock()
		e.deadCalls[path] = true
		e.mu.Unlock()
		return errors.New("通话已结束")
	} else if alive && c.State == "active" {
		return nil
	}
	if _, err := e.mm(ctx, "--timeout=15", "-o", path, "--accept"); err != nil {
		if c, gone, alive := e.queryCall(ctx, path); gone {
			e.mu.Lock()
			e.deadCalls[path] = true
			e.mu.Unlock()
			return errors.New("通话已结束")
		} else if alive && c.State == "active" {
			return nil
		}
		return fmt.Errorf("accept call: %w", err)
	}
	return nil
}

// Hangup ends a live call and is idempotent: hanging up a call that already
// ended (far end hung up first, or the UI button was tapped twice) succeeds.
// ModemManager rejects "--hangup" with "This call was not active, cannot
// hangup" in that case, which used to surface as an error popup in the app.
func (e *E5) Hangup(ctx context.Context, id string) error {
	ctx, cancel := detach(ctx, 20*time.Second)
	defer cancel()
	cid, ok := e5CallID(id)
	if !ok {
		return errors.New("invalid call ID")
	}
	path := e5CallPrefix + cid
	if _, gone, _ := e.queryCall(ctx, path); gone {
		e.mu.Lock()
		e.deadCalls[path] = true
		e.mu.Unlock()
		return nil
	}
	if _, err := e.mm(ctx, "--timeout=15", "-o", path, "--hangup"); err != nil {
		if _, gone, _ := e.queryCall(ctx, path); gone {
			e.mu.Lock()
			e.deadCalls[path] = true
			e.mu.Unlock()
			return nil
		}
		return fmt.Errorf("hangup call: %w", err)
	}
	e.mu.Lock()
	e.deadCalls[path] = true
	e.mu.Unlock()
	return nil
}

// Hold parks the active call; Resume brings it back.
func (e *E5) Hold(ctx context.Context, id string) error   { return e.holdResume(ctx, id, true) }
func (e *E5) Resume(ctx context.Context, id string) error { return e.holdResume(ctx, id, false) }

func (e *E5) holdResume(ctx context.Context, id string, hold bool) error {
	ctx, cancel := detach(ctx, 20*time.Second)
	defer cancel()
	cid, ok := e5CallID(id)
	if !ok {
		return errors.New("invalid call ID")
	}
	path := e5CallPrefix + cid
	if c, gone, alive := e.queryCall(ctx, path); gone {
		e.mu.Lock()
		e.deadCalls[path] = true
		e.mu.Unlock()
		return errors.New("通话已结束")
	} else if alive && c.State != "active" && c.State != "held" {
		return errors.New("通话未接通，无法保持")
	}
	action, chld := "--resume", "AT+CHLD=1"
	if hold {
		action, chld = "--hold", "AT+CHLD=2"
	}
	if _, err := e.mm(ctx, "--timeout=10", "-o", path, action); err == nil {
		return nil
	}
	// Firmware mmcli builds without --hold/--resume fall back to the 3GPP
	// call-hold supplementary service through the generic AT bridge.
	if out, err := e.mm(ctx, "--timeout=10", "-m", "any", "--command="+chld); err != nil {
		if c, gone, alive := e.queryCall(ctx, path); gone {
			e.mu.Lock()
			e.deadCalls[path] = true
			e.mu.Unlock()
			return errors.New("通话已结束")
		} else if alive && c.State == map[bool]string{true: "held", false: "active"}[hold] {
			return nil
		}
		return fmt.Errorf("hold call: %w (%s)", err, strings.TrimSpace(out))
	}
	return nil
}

// SendDTMF plays one in-call DTMF tone ("0"-"9", "*", "#") for IVR menus.
// The device ships a patched mmcli exposing --send-dtmf (the same call the
// vendor phone UI uses); ModemManager rejects it unless the call is active.
func (e *E5) SendDTMF(ctx context.Context, id, digit string) error {
	ctx, cancel := detach(ctx, 10*time.Second)
	defer cancel()
	cid, ok := e5CallID(id)
	if !ok {
		return errors.New("invalid call ID")
	}
	if len(digit) != 1 || !strings.Contains("0123456789*#", digit) {
		return errors.New("invalid DTMF digit")
	}
	path := e5CallPrefix + cid
	if c, gone, alive := e.queryCall(ctx, path); gone {
		e.mu.Lock()
		e.deadCalls[path] = true
		e.mu.Unlock()
		return errors.New("通话已结束")
	} else if alive && c.State != "active" {
		return errors.New("通话未接通，无法发送按键")
	}
	if _, err := e.mm(ctx, "--timeout=5", "-o", path, "--send-dtmf="+digit); err != nil {
		if c, gone, alive := e.queryCall(ctx, path); gone {
			e.mu.Lock()
			e.deadCalls[path] = true
			e.mu.Unlock()
			return errors.New("通话已结束")
		} else if alive && c.State != "active" {
			return errors.New("通话未接通，无法发送按键")
		}
		msg := err.Error()
		if strings.Contains(msg, "couldn't find call") || strings.Contains(msg, "not active") {
			e.mu.Lock()
			e.deadCalls[path] = true
			e.mu.Unlock()
			return errors.New("通话已结束")
		}
		return fmt.Errorf("send dtmf: %w", err)
	}
	return nil
}

// AudioAvailable reports whether the remote voice taps can be opened: the
// vendor voice scene service and the ALSA tools it depends on must exist (see
// e5_audio.go for the exact PCM front-ends and mixer switches).
func (e *E5) AudioAvailable() bool {
	return lookPath(e5ArecordPath, "arecord") != "" &&
		lookPath(e5AplayPath, "aplay") != "" &&
		lookPath(e5AmixerPath, "amixer") != ""
}

// Events exposes modem events (sms.new, call.update).
func (e *E5) Events() <-chan Event { return e.events }

// Close stops polling. The events channel is intentionally left open: the
// server's fan-out goroutine exits with the process.
func (e *E5) Close() error {
	e.once.Do(func() { close(e.closed) })
	return nil
}

// ---------------------------------------------------------------- events

// hasLiveCalls reports whether the last call poll saw a call still in
// progress (dialing/alerting/ringing/active/held).
func (e *E5) hasLiveCalls() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return len(e.lastCalls) > 0
}

// pollLoop polls calls quickly while a call is in progress so answer/active
// state changes reach the phone without the 2 s idle latency, and stays at
// the slow cadence while idle to keep mmcli quiet.
func (e *E5) pollLoop() {
	smsT := time.NewTicker(e.pollSMSInterval)
	defer smsT.Stop()
	callT := time.NewTimer(e.pollCallInterval)
	defer callT.Stop()
	for {
		select {
		case <-e.closed:
			return
		case <-smsT.C:
			e.pollSMS()
		case <-callT.C:
			e.pollCalls()
			next := e.pollCallInterval
			if e.hasLiveCalls() {
				next = e.pollLiveCallInterval
			}
			callT.Reset(next)
		}
	}
}

func (e *E5) pollSMS() {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	list, err := e.ListSMS(ctx)
	if err != nil {
		return
	}
	e.mu.Lock()
	seeded := e.smsSeeded
	var fresh []SMS
	for _, s := range list {
		if s.ID == "" || e.knownSMS[s.ID] {
			continue
		}
		e.knownSMS[s.ID] = true
		if seeded && s.Dir == "in" {
			fresh = append(fresh, s)
		}
	}
	e.smsSeeded = true
	e.mu.Unlock()
	for _, s := range fresh {
		cp := s
		e.emit(Event{Type: "sms.new", SMS: &cp})
	}
}

func (e *E5) pollCalls() {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	calls, err := e.ActiveCalls(ctx)
	if err != nil {
		return
	}
	cur := make(map[string]Call, len(calls))
	for _, c := range calls {
		cur[c.ID] = c
	}
	e.mu.Lock()
	var evs []Event
	for id, c := range cur {
		if old, ok := e.lastCalls[id]; !ok || old.State != c.State {
			cc := c
			evs = append(evs, Event{Type: "call.update", Call: &cc})
		}
	}
	for id, old := range e.lastCalls {
		if _, ok := cur[id]; !ok {
			cc := old
			cc.State = "ended"
			delete(e.firstSeen, id)
			evs = append(evs, Event{Type: "call.update", Call: &cc})
		}
	}
	e.lastCalls = cur
	e.mu.Unlock()
	for _, ev := range evs {
		e.emit(ev)
	}
}
