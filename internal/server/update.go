package server

import (
	"errors"
	"io"
	"net/http"
	"time"

	"simgate/internal/selfupdate"
)

// SetUpdater enables POST /api/v1/system/update with the given updater.
// Must be called before Start(); passing nil disables the endpoint.
func (s *Server) SetUpdater(u *selfupdate.Updater) {
	s.updater = u
}

// handleSystemUpdate accepts a signed SGUP1 package (raw body), verifies it
// and stages it for the next restart. The response is flushed before the
// daemon exits so the caller sees the accepted result; procd respawns the
// new binary, which clears the pending marker after a successful health
// check or rolls back after repeated startup failures.
func (s *Server) handleSystemUpdate(w http.ResponseWriter, r *http.Request, c *Client) {
	up := s.updater
	if up == nil {
		writeErr(w, http.StatusNotFound, "此设备未启用自更新")
		return
	}
	// Refuse to swap the binary while a call is up: the voice path lives in
	// this process and restarting would drop the call.
	calls, err := s.modem.ActiveCalls(r.Context())
	if err != nil {
		writeErr(w, http.StatusBadGateway, "无法确认通话状态，暂不更新: "+err.Error())
		return
	}
	if len(calls) > 0 {
		s.diagf("system update rejected: call in progress (%d active)", len(calls))
		writeErr(w, http.StatusConflict, "通话中不能更新，请先挂断")
		return
	}

	body, err := io.ReadAll(io.LimitReader(r.Body, int64(selfupdate.MaxPackageSize)+1))
	if err != nil {
		writeErr(w, http.StatusBadRequest, "读取更新包失败: "+err.Error())
		return
	}
	if len(body) > selfupdate.MaxPackageSize {
		writeErr(w, http.StatusRequestEntityTooLarge, "更新包过大")
		return
	}

	res, err := up.Apply(body)
	if err != nil {
		s.diagf("system update by %s (%s) rejected: %v", c.Name, c.ID, err)
		status := http.StatusBadRequest
		switch {
		case errors.Is(err, selfupdate.ErrBusy), errors.Is(err, selfupdate.ErrSameVersion):
			status = http.StatusConflict
		}
		writeErr(w, status, err.Error())
		return
	}

	s.diagf("system update accepted by %s (%s): %s -> %s sha256=%s size=%d",
		c.Name, c.ID, res.PrevVersion, res.Version, res.SHA256, res.Size)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"status":       "restarting",
		"version":      res.Version,
		"prev_version": res.PrevVersion,
		"size":         res.Size,
		"sha256":       res.SHA256,
	})
	if f, ok := w.(http.Flusher); ok {
		f.Flush()
	}
	up.ScheduleRestart(500 * time.Millisecond)
}
