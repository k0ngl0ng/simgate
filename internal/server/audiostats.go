package server

import "time"

// AudioStat is the per-call voice transport counter exposed by /api/v1/diag
// (P1-5): how many frames/bytes went out (device -> client) and came in
// (client -> device), whether the stream was encrypted, and how many inbound
// frames failed authentication/decoding.
type AudioStat struct {
	CallID    string    `json:"call"`
	Enc       bool      `json:"enc"`
	StartedAt time.Time `json:"started_at"`
	OutFrames int64     `json:"out_frames"`
	OutBytes  int64     `json:"out_bytes"`
	InFrames  int64     `json:"in_frames"`
	InBytes   int64     `json:"in_bytes"`
	Dropped   int64     `json:"dropped"`
}

// audioStatAdd runs fn on the stats entry for callID, creating it on first use.
// Only the most recent 32 calls are kept.
func (s *Server) audioStatAdd(callID string, fn func(*AudioStat)) {
	s.audioStatMu.Lock()
	defer s.audioStatMu.Unlock()
	if s.audioStats == nil {
		s.audioStats = map[string]*AudioStat{}
	}
	st, ok := s.audioStats[callID]
	if !ok {
		if len(s.audioStats) >= 32 {
			var oldestID string
			var oldest time.Time
			for id, v := range s.audioStats {
				if oldestID == "" || v.StartedAt.Before(oldest) {
					oldestID, oldest = id, v.StartedAt
				}
			}
			delete(s.audioStats, oldestID)
		}
		st = &AudioStat{CallID: callID, StartedAt: time.Now()}
		s.audioStats[callID] = st
	}
	if fn != nil {
		fn(st)
	}
}

// audioStatsSnapshot returns a copy of all audio counters for /diag.
func (s *Server) audioStatsSnapshot() []AudioStat {
	s.audioStatMu.Lock()
	defer s.audioStatMu.Unlock()
	out := make([]AudioStat, 0, len(s.audioStats))
	for _, v := range s.audioStats {
		out = append(out, *v)
	}
	// newest first
	for i := 1; i < len(out); i++ {
		for j := i; j > 0 && out[j].StartedAt.After(out[j-1].StartedAt); j-- {
			out[j], out[j-1] = out[j-1], out[j]
		}
	}
	return out
}
