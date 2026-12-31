// Package modem defines the modem abstraction used by SIMGate.
//
// A backend talks to the cellular baseband (AT over a serial port, the
// ModemManager ubus/DBus layer, or a simulated modem for development) and
// normalises SMS, call control and voice PCM into the types below.
package modem

import (
	"context"
	"errors"
	"time"
)

var (
	// ErrNoAudio is returned when the backend has no voice PCM path
	// (e.g. ALSA capture/playback device not configured).
	ErrNoAudio = errors.New("modem: voice audio not available")
	// ErrUnsupported is returned by backends that cannot do a given operation.
	ErrUnsupported = errors.New("modem: operation not supported by this backend")
	// ErrNotFound is returned when an SMS or call ID does not exist.
	ErrNotFound = errors.New("modem: not found")
)

// SMS is one stored message (inbox or sent).
type SMS struct {
	ID     string    `json:"id"`
	Dir    string    `json:"dir"`  // "in" | "out"
	Peer   string    `json:"peer"` // sender for "in", recipient for "out"
	Text   string    `json:"text"`
	TS     time.Time `json:"ts"`
	Read   bool      `json:"read"`
	Status string    `json:"status,omitempty"` // out only: pending | sent | failed
	Card   *int      `json:"card,omitempty"`   // origin / send card 0|1 when known
	Sim    string    `json:"sim,omitempty"`    // "SIM1" | "SIM2"
}

// SIMSlot is one physical SIM slot as reported by the backend.
type SIMSlot struct {
	Card     int    `json:"card"`
	Name     string `json:"name"`
	Present  bool   `json:"present"`
	Active   bool   `json:"active"` // the card the modem/data connection is on
	Operator string `json:"operator,omitempty"`
}

// SIMInfo is the dual-SIM snapshot (which card is active, which slots are populated).
type SIMInfo struct {
	Active   int       `json:"active"`
	DualSIM  bool      `json:"dual_sim"`
	Operator string    `json:"operator,omitempty"`
	Slots    []SIMSlot `json:"slots"`
}

// SIMInfoProvider is implemented by backends that can report SIM slots.
type SIMInfoProvider interface {
	SIMInfo(ctx context.Context) (SIMInfo, error)
}

// CardSMSSender is implemented by backends that can submit a message through a
// chosen SIM card without switching the active data card.
type CardSMSSender interface {
	SendSMSOnCard(ctx context.Context, to, text string, card int) (SMS, error)
}

// Call states: dialing, alerting, ringing, active, held, ended.
type Call struct {
	ID        string    `json:"id"`
	Number    string    `json:"number"`
	Dir       string    `json:"dir"`   // "in" | "out"
	State     string    `json:"state"` // see above
	StartedAt time.Time `json:"started_at"`
}

// Status is a snapshot of the modem / SIM registration state.
type Status struct {
	Backend    string `json:"backend"`
	Present    bool   `json:"present"`
	Registered bool   `json:"registered"`
	Operator   string `json:"operator,omitempty"`
	Signal     int    `json:"signal"` // 0..5
	Number     string `json:"number,omitempty"`
	Model      string `json:"model,omitempty"`
	IMEI       string `json:"imei,omitempty"`
	Error      string `json:"error,omitempty"`
}

// Event is pushed to API subscribers.
type Event struct {
	Type   string  `json:"type"` // sms.new | call.update | status
	SMS    *SMS    `json:"sms,omitempty"`
	Call   *Call   `json:"call,omitempty"`
	Status *Status `json:"status,omitempty"`
}

// AudioSession is a bidirectional 8 kHz mono S16LE PCM path for an active call.
// Read yields downlink audio (modem -> app), Write accepts uplink audio
// (app -> modem). Implementations must be safe for one concurrent reader
// and one concurrent writer.
type AudioSession interface {
	Read(p []byte) (int, error)
	Write(p []byte) (int, error)
	Close() error
}

// Modem is the backend interface.
type Modem interface {
	Name() string
	Status(ctx context.Context) (Status, error)
	ListSMS(ctx context.Context) ([]SMS, error)
	SendSMS(ctx context.Context, to, text string) (SMS, error)
	// DeleteSMS removes one stored message. Backends that cannot delete
	// module-side records return ErrUnsupported (local-only records are
	// still removed from the in-memory list).
	DeleteSMS(ctx context.Context, id string) error
	ActiveCalls(ctx context.Context) ([]Call, error)
	Dial(ctx context.Context, number string) (Call, error)
	Answer(ctx context.Context, id string) error
	Hangup(ctx context.Context, id string) error
	// Hold parks an active call; Resume brings a held call back.
	Hold(ctx context.Context, id string) error
	Resume(ctx context.Context, id string) error
	SendDTMF(ctx context.Context, id, digit string) error
	OpenAudio(ctx context.Context, callID string) (AudioSession, error)
	Events() <-chan Event
	Close() error
}
