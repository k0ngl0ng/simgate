package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"regexp"
	"sync"
	"time"
)

// Idempotent side-effecting operations (SMS send, dial).
//
// Clients attach an optional request_id to POST /api/v1/sms and
// POST /api/v1/call/dial. The intent is recorded (pending) BEFORE the modem
// command runs, and the outcome is stored afterwards, so a retry that reuses
// the same request_id replays the original result instead of issuing a second
// AT command. A record left pending by a crash becomes uncertain on the next
// load and is never re-executed automatically.
//
// Records are keyed by (paired client ID, request_id) and persisted to
// <StateDir>/ops.json (0600, atomic rename). Requests without request_id keep
// the legacy behaviour untouched.

const (
	opKindSMS  = "sms"
	opKindDial = "dial"

	opPending   = "pending"
	opDone      = "done"
	opUncertain = "uncertain"

	// opDoneRetention keeps completed results long enough for a client that
	// retried after a network drop to still collect the outcome; uncertain
	// records stay longer because an operator may need to reconcile them.
	opDoneRetention      = 24 * time.Hour
	opUncertainRetention = 7 * 24 * time.Hour
	opMaxRecords         = 512
)

var requestIDRe = regexp.MustCompile(`^[A-Za-z0-9_.:-]{8,128}$`)

// validRequestID enforces the documented request_id shape.
func validRequestID(s string) bool { return requestIDRe.MatchString(s) }

// opKey builds the in-memory lookup key. The NUL byte cannot appear in a
// client ID or a request_id (both restricted to safe characters).
func opKey(clientID, requestID string) string { return clientID + "\x00" + requestID }

// opPayloadHash fingerprints the request content so the same request_id with a
// different body is rejected (409) instead of silently replaying or re-sending.
func opPayloadHash(parts ...string) string {
	h := sha256.New()
	for _, p := range parts {
		_, _ = h.Write([]byte(p))
		_, _ = h.Write([]byte{'\n'})
	}
	return hex.EncodeToString(h.Sum(nil))
}

type opRecord struct {
	ClientID    string          `json:"client_id"`
	RequestID   string          `json:"request_id"`
	Kind        string          `json:"kind"`
	PayloadHash string          `json:"payload_hash"`
	Status      string          `json:"status"` // pending | done | uncertain
	Response    json.RawMessage `json:"response,omitempty"`
	CreatedAt   time.Time       `json:"created_at"`
	UpdatedAt   time.Time       `json:"updated_at"`
}

type opStore struct {
	mu   sync.Mutex
	path string
	ops  []*opRecord
	now  func() time.Time
}

// newOpStore loads persisted operations from path. Records still pending from
// a previous process are promoted to uncertain: the modem command may or may
// not have run, so it must not be re-executed.
func newOpStore(path string) *opStore {
	st := &opStore{path: path, now: time.Now}
	b, err := os.ReadFile(path)
	if err == nil && len(b) > 0 {
		var recs []*opRecord
		if json.Unmarshal(b, &recs) == nil {
			for _, r := range recs {
				if r == nil || r.ClientID == "" || r.RequestID == "" {
					continue
				}
				if r.Status == opPending {
					r.Status = opUncertain
					r.UpdatedAt = st.now()
				}
				st.ops = append(st.ops, r)
			}
		}
	}
	st.pruneLocked()
	return st
}

func (st *opStore) pruneLocked() {
	now := st.now()
	kept := st.ops[:0]
	for _, r := range st.ops {
		age := now.Sub(r.UpdatedAt)
		switch r.Status {
		case opDone:
			if age > opDoneRetention {
				continue
			}
		case opUncertain:
			if age > opUncertainRetention {
				continue
			}
		}
		kept = append(kept, r)
	}
	st.ops = kept
	// Hard cap: drop the oldest finished/uncertain records first; pending
	// records are only ever added by an in-flight request (few at a time).
	for len(st.ops) > opMaxRecords {
		idx := -1
		for i, r := range st.ops {
			if r.Status == opDone || r.Status == opUncertain {
				idx = i
				break
			}
		}
		if idx < 0 {
			break
		}
		st.ops = append(st.ops[:idx], st.ops[idx+1:]...)
	}
}

func (st *opStore) saveLocked() {
	if st.path == "" {
		return
	}
	recs := st.ops
	if recs == nil {
		recs = []*opRecord{}
	}
	b, err := json.MarshalIndent(recs, "", "  ")
	if err != nil {
		return
	}
	tmp := st.path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return
	}
	_ = os.Rename(tmp, st.path)
}

func (st *opStore) findLocked(clientID, requestID string) *opRecord {
	for _, r := range st.ops {
		if r.ClientID == clientID && r.RequestID == requestID {
			return r
		}
	}
	return nil
}

// reserve claims requestID for clientID. It returns:
//   - existing != nil: a record already exists; either it is a replay/conflict,
//     or the caller checks Status to decide how to answer;
//   - conflict true: the ID is already bound to a different kind or payload;
//   - otherwise the record was created pending and the caller should execute.
func (st *opStore) reserve(clientID, kind, requestID, payloadHash string) (existing *opRecord, conflict bool) {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.pruneLocked()
	if r := st.findLocked(clientID, requestID); r != nil {
		if r.Kind != kind || r.PayloadHash != payloadHash {
			return nil, true
		}
		cp := *r
		return &cp, false
	}
	now := st.now()
	st.ops = append(st.ops, &opRecord{
		ClientID:    clientID,
		RequestID:   requestID,
		Kind:        kind,
		PayloadHash: payloadHash,
		Status:      opPending,
		CreatedAt:   now,
		UpdatedAt:   now,
	})
	st.saveLocked()
	return nil, false
}

// finish records the terminal state of a reserved operation.
func (st *opStore) finish(clientID, requestID, status string, response []byte) {
	st.mu.Lock()
	defer st.mu.Unlock()
	r := st.findLocked(clientID, requestID)
	if r == nil {
		return
	}
	r.Status = status
	r.UpdatedAt = st.now()
	if response != nil {
		r.Response = append(json.RawMessage(nil), response...)
	} else {
		r.Response = nil
	}
	st.saveLocked()
}

// drop removes a reservation after a definitive failure (nothing reached the
// modem / the command was rejected outright), so the same request_id may be
// used again without returning an uncertain outcome.
func (st *opStore) drop(clientID, requestID string) {
	st.mu.Lock()
	defer st.mu.Unlock()
	for i, r := range st.ops {
		if r.ClientID == clientID && r.RequestID == requestID {
			st.ops = append(st.ops[:i], st.ops[i+1:]...)
			st.saveLocked()
			return
		}
	}
}

// replayOp handles a request that carries a request_id. It returns true when a
// response has been written (replay, pending, uncertain or conflict) and false
// when the caller now owns a fresh pending reservation and should execute.
func (s *Server) replayOp(w http.ResponseWriter, c *Client, kind, requestID, payloadHash string) bool {
	existing, conflict := s.ops.reserve(c.ID, kind, requestID, payloadHash)
	if conflict {
		s.diagf("%s request_id=%s by %s CONFLICT (different payload)", kind, requestID, c.Name)
		writeJSON(w, http.StatusConflict, map[string]string{"error": "request_id 已用于不同的请求内容", "code": "request_id_conflict"})
		return true
	}
	if existing == nil {
		return false
	}
	switch existing.Status {
	case opDone:
		w.Header().Set("X-SIMGate-Replay", "1")
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(existing.Response)
		s.diagf("%s replay request_id=%s by %s", kind, requestID, c.Name)
	case opPending:
		w.Header().Set("Retry-After", "1")
		writeJSON(w, http.StatusAccepted, map[string]any{"status": "pending", "request_id": requestID})
		s.diagf("%s pending replay request_id=%s by %s", kind, requestID, c.Name)
	default: // uncertain
		writeUnconfirmed(w, "上次请求结果未确认，请先核对，不要重复操作")
		s.diagf("%s uncertain replay request_id=%s by %s", kind, requestID, c.Name)
	}
	return true
}
