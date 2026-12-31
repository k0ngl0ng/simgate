package modem

import (
	"context"
	"errors"
	"fmt"
	"math"
	"strings"
	"sync"
	"time"
)

// Mock is a fully in-memory modem used for demos, UI development and tests.
type Mock struct {
	mu     sync.Mutex
	seq    int
	sms    []SMS
	calls  map[string]*Call
	order  []string
	events chan Event
	closed chan struct{}
	once   sync.Once
}

// NewMock builds a mock modem with a small amount of example data.
func NewMock() *Mock {
	m := &Mock{
		seq:    100,
		calls:  map[string]*Call{},
		events: make(chan Event, 64),
		closed: make(chan struct{}),
	}
	now := time.Now()
	m.sms = []SMS{
		{ID: "m1", Dir: "in", Peer: "+8613800138000", Text: "【SIMGate】演示模式已启动：短信、拨号与来电均可在本页体验。", TS: now.Add(-9 * time.Minute), Read: true},
		{ID: "m2", Dir: "in", Peer: "10086", Text: "您本月已使用流量 3.2GB，剩余 17.8GB。", TS: now.Add(-42 * time.Minute), Read: false},
	}
	return m
}

func (m *Mock) Name() string { return "mock" }

func (m *Mock) nextID(prefix string) string {
	m.seq++
	return fmt.Sprintf("%s%d", prefix, m.seq)
}

func (m *Mock) emit(ev Event) {
	select {
	case m.events <- ev:
	default:
	}
}

func (m *Mock) Status(ctx context.Context) (Status, error) {
	return Status{
		Backend:    "mock",
		Present:    true,
		Registered: true,
		Operator:   "SIMGate Demo",
		Signal:     4,
		Number:     "+8613800000000",
		Model:      "SIMGate Mock Modem",
		IMEI:       "860000000000001",
	}, nil
}

func (m *Mock) ListSMS(ctx context.Context) ([]SMS, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]SMS, len(m.sms))
	copy(out, m.sms)
	// newest first
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, nil
}

func (m *Mock) SendSMS(ctx context.Context, to, text string) (SMS, error) {
	if to == "" || text == "" {
		return SMS{}, errors.New("mock: recipient and text are required")
	}
	m.mu.Lock()
	id := m.nextID("m")
	s := SMS{ID: id, Dir: "out", Peer: to, Text: text, TS: time.Now(), Status: "sent"}
	m.sms = append(m.sms, s)
	m.mu.Unlock()
	m.emit(Event{Type: "sms.new", SMS: &s})
	return s, nil
}

// SendSMSOnCard mirrors the real device's per-card submission in demo mode.
func (m *Mock) SendSMSOnCard(ctx context.Context, to, text string, card int) (SMS, error) {
	if card != 0 && card != 1 {
		return SMS{}, errors.New("invalid SIM card (must be 0 or 1)")
	}
	s, err := m.SendSMS(ctx, to, text)
	if err != nil {
		return s, err
	}
	s.Card = &card
	s.Sim = fmt.Sprintf("SIM%d", card+1)
	return s, nil
}

// SIMInfo reports a single populated slot in demo mode.
func (m *Mock) SIMInfo(ctx context.Context) (SIMInfo, error) {
	return SIMInfo{
		Active:   0,
		DualSIM:  false,
		Operator: "SIMGate Demo",
		Slots:    []SIMSlot{{Card: 0, Name: "SIM1", Present: true, Active: true, Operator: "SIMGate Demo"}},
	}, nil
}

// DeleteSMS removes a message from the in-memory store.
func (m *Mock) DeleteSMS(ctx context.Context, id string) error {
	m.mu.Lock()
	idx := -1
	for i, s := range m.sms {
		if s.ID == id {
			idx = i
			break
		}
	}
	if idx < 0 {
		m.mu.Unlock()
		return ErrNotFound
	}
	m.sms = append(m.sms[:idx], m.sms[idx+1:]...)
	m.mu.Unlock()
	m.emit(Event{Type: "sms.deleted", SMS: &SMS{ID: id}})
	return nil
}

// InjectIncomingSMS simulates an inbound message (tests / demo helper).
func (m *Mock) InjectIncomingSMS(from, text string) SMS {
	m.mu.Lock()
	id := m.nextID("m")
	s := SMS{ID: id, Dir: "in", Peer: from, Text: text, TS: time.Now()}
	m.sms = append(m.sms, s)
	m.mu.Unlock()
	m.emit(Event{Type: "sms.new", SMS: &s})
	return s
}

func (m *Mock) ActiveCalls(ctx context.Context) ([]Call, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Call
	for _, id := range m.order {
		c := m.calls[id]
		if c != nil && c.State != "ended" {
			out = append(out, *c)
		}
	}
	return out, nil
}

func (m *Mock) Dial(ctx context.Context, number string) (Call, error) {
	if number == "" {
		return Call{}, errors.New("mock: number is required")
	}
	m.mu.Lock()
	id := m.nextID("c")
	c := &Call{ID: id, Number: number, Dir: "out", State: "dialing", StartedAt: time.Now()}
	m.calls[id] = c
	m.order = append(m.order, id)
	cp := *c
	m.mu.Unlock()
	m.emit(Event{Type: "call.update", Call: &cp})

	go func() {
		time.Sleep(1500 * time.Millisecond)
		m.mu.Lock()
		cur := m.calls[id]
		if cur == nil || cur.State != "dialing" {
			m.mu.Unlock()
			return
		}
		cur.State = "active"
		cp := *cur
		m.mu.Unlock()
		m.emit(Event{Type: "call.update", Call: &cp})
	}()
	return cp, nil
}

// InjectIncomingCall simulates a ringing call (tests / demo helper).
func (m *Mock) InjectIncomingCall(number string) Call {
	m.mu.Lock()
	id := m.nextID("c")
	c := &Call{ID: id, Number: number, Dir: "in", State: "ringing", StartedAt: time.Now()}
	m.calls[id] = c
	m.order = append(m.order, id)
	cp := *c
	m.mu.Unlock()
	m.emit(Event{Type: "call.update", Call: &cp})
	return cp
}

func (m *Mock) Answer(ctx context.Context, id string) error {
	m.mu.Lock()
	c := m.calls[id]
	if c == nil || c.State == "ended" {
		m.mu.Unlock()
		return ErrNotFound
	}
	c.State = "active"
	cp := *c
	m.mu.Unlock()
	m.emit(Event{Type: "call.update", Call: &cp})
	return nil
}

func (m *Mock) Hangup(ctx context.Context, id string) error {
	m.mu.Lock()
	c := m.calls[id]
	if c == nil {
		m.mu.Unlock()
		return ErrNotFound
	}
	c.State = "ended"
	cp := *c
	m.mu.Unlock()
	m.emit(Event{Type: "call.update", Call: &cp})
	return nil
}

// Hold parks an active mock call.
func (m *Mock) Hold(ctx context.Context, id string) error { return m.moveCall(id, "active", "held") }

// Resume brings a held mock call back to active.
func (m *Mock) Resume(ctx context.Context, id string) error { return m.moveCall(id, "held", "active") }

func (m *Mock) moveCall(id, from, to string) error {
	m.mu.Lock()
	c := m.calls[id]
	if c == nil || c.State == "ended" {
		m.mu.Unlock()
		return ErrNotFound
	}
	if c.State != from {
		state := c.State
		m.mu.Unlock()
		return fmt.Errorf("mock: call is %s", state)
	}
	c.State = to
	cp := *c
	m.mu.Unlock()
	m.emit(Event{Type: "call.update", Call: &cp})
	return nil
}

// SendDTMF accepts a tone for an active mock call.
func (m *Mock) SendDTMF(ctx context.Context, id, digit string) error {
	if len(digit) != 1 || !strings.Contains("0123456789*#", digit) {
		return errors.New("mock: invalid DTMF digit")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	c := m.calls[id]
	if c == nil || c.State == "ended" {
		return ErrNotFound
	}
	if c.State != "active" {
		return errors.New("mock: call is not active")
	}
	return nil
}

// AudioAvailable reports that the mock backend can always fake a PCM stream.
func (m *Mock) AudioAvailable() bool { return true }

func (m *Mock) OpenAudio(ctx context.Context, callID string) (AudioSession, error) {
	m.mu.Lock()
	c := m.calls[callID]
	m.mu.Unlock()
	if c == nil || c.State == "ended" {
		return nil, ErrNotFound
	}
	return &mockAudio{phase: 0}, nil
}

func (m *Mock) Events() <-chan Event { return m.events }

func (m *Mock) Close() error {
	m.once.Do(func() {
		close(m.closed)
		close(m.events)
	})
	return nil
}

// mockAudio synthesises a quiet 440 Hz tone so the audio pipeline can be
// exercised end to end without hardware.
type mockAudio struct {
	mu     sync.Mutex
	phase  float64
	closed bool
}

func (a *mockAudio) Read(p []byte) (int, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closed {
		return 0, errors.New("audio closed")
	}
	n := len(p) &^ 1 // whole samples
	const rate, freq = 8000.0, 440.0
	for i := 0; i+1 < n; i += 2 {
		v := int16(math.Sin(a.phase) * 2200)
		p[i] = byte(v)
		p[i+1] = byte(v >> 8)
		a.phase += 2 * math.Pi * freq / rate
		if a.phase > 2*math.Pi {
			a.phase -= 2 * math.Pi
		}
	}
	if n > 0 {
		time.Sleep(time.Duration(n/16) * time.Millisecond) // ~16 bytes per ms
	}
	return n, nil
}

func (a *mockAudio) Write(p []byte) (int, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closed {
		return 0, errors.New("audio closed")
	}
	return len(p), nil
}

func (a *mockAudio) Close() error {
	a.mu.Lock()
	a.closed = true
	a.mu.Unlock()
	return nil
}
