package modem

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

// AudioDebugf, when set by the server to its diagnostic ring, records voice
// path events: session open/close, tap spawns and exits, arecord/aplay stderr,
// recycle reasons and PCM throughput. Left nil (no logging) by tests.
var AudioDebugf func(format string, args ...any)

func audioDebugf(format string, args ...any) {
	if f := AudioDebugf; f != nil {
		f(format, args...)
	}
}

// lineWriter forwards a child process's stderr to the diagnostic log, one
// line at a time (arecord/aplay report ALSA failures such as "Device or
// resource busy" / "Input/output error" there and exit).
type lineWriter struct {
	mu     sync.Mutex
	prefix string
	buf    []byte
}

func (l *lineWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	l.buf = append(l.buf, p...)
	for {
		i := bytes.IndexByte(l.buf, '\n')
		if i < 0 {
			break
		}
		line := strings.TrimSpace(string(l.buf[:i]))
		l.buf = l.buf[i+1:]
		if line != "" {
			audioDebugf("%s stderr: %s", l.prefix, line)
		}
	}
	if len(l.buf) > 512 {
		l.buf = l.buf[len(l.buf)-512:]
	}
	l.mu.Unlock()
	return len(p), nil
}

var audioSeq struct {
	sync.Mutex
	n uint64
}

func nextAudioID() uint64 {
	audioSeq.Lock()
	defer audioSeq.Unlock()
	audioSeq.n++
	return audioSeq.n
}

// Call audio on the Changxing-60 / E5 platform.
//
// The vendor e5-voice-native daemon (kept running by the firmware) opens the
// hostless FE_ST_VOICE PCM (hw:0,5) and applies the DSP voice scene as soon as
// a call goes active; the modem then routes voice between VBC and the codec
// internally. That hostless FE carries no AP DMA, so it cannot be read or
// written. The two front-ends that do expose the call to the application
// processor stay closed until their mixer switches are turned on:
//
//	hw:0,9  (FE_ST_VOICE_C, capture)   modem downlink -> AP    S_VOICE_CAP_C SWITCH
//	hw:0,18 (FE_ST_VOICE_PCM_P, play)  AP uplink -> modem      S_VOICE_PCM_P SWITCH
//
// Both are 8 kHz mono S16_LE with period 640 / buffer 1280 frames (the values
// the stock DSP scene uses). A tap only carries audio when it is opened AFTER
// the DSP has entered the phase whose audio it should carry: during an
// outgoing call's dialing phase the DSP is still in the call-setup profile
// (capture yields silence, or dies with PCM EIO when the DSP switches to the
// ring-back profile as alerting starts), and a tap left open across that
// switch stays broken for the rest of alerting. So the taps are opened once
// the observer reports ringing-out (earlier media: carrier ringback, colour
// ring-back tone, busy / switched-off prompt) or active, and incoming calls
// only once active. A tap that dies on a later transition (alerting ->
// active) or whose child exits is recycled (switches off, taps closed after a
// settle delay, switches on, taps reopened) and the fresh open after the new
// profile is in effect delivers audio again.
//
// While the remote bridge is up the device's own earpiece/speaker is muted so
// the room does not hear the far end twice; the original mixer values are
// restored when the session closes.

const (
	e5Card          = "0"
	e5DownDev       = "hw:0,9"  // FE_ST_VOICE_C capture
	e5UpDev         = "hw:0,18" // FE_ST_VOICE_PCM_P playback
	e5ToneRate      = 8000
	e5PeriodFrames  = 640
	e5BufferFrames  = 1280
	e5VoiceStatusP  = "/run/e5-voice-audio/status.json"
	e5AplayPath     = "/usr/bin/aplay"
	e5ArecordPath   = "/usr/bin/arecord"
	e5AmixerPath    = "/usr/bin/amixer"
	e5SwitchCapC    = "S_VOICE_CAP_C SWITCH"
	e5SwitchPCMPlay = "S_VOICE_PCM_P SWITCH"
	e5MuteADCGain   = "VBC ADC2 DG Set"
	e5MuteSpeaker   = "Speaker Mute"
	e5MuteEarpiece  = "Earpiece Mute"
)

var (
	e5PCMArgs = []string{
		"-f", "S16_LE", "-r", "8000", "-c", "1", "-t", "raw", "-q",
		fmt.Sprintf("--period-size=%d", e5PeriodFrames),
		fmt.Sprintf("--buffer-size=%d", e5BufferFrames),
	}
	e5SavedControls = []string{
		e5SwitchCapC, e5SwitchPCMPlay,
		e5MuteADCGain, e5MuteSpeaker, e5MuteEarpiece,
	}
	// e5MuteControls silence the device itself while the bridge carries the
	// call: its own earpiece/speaker (so the room does not hear the far end
	// twice) and the device microphone gain ADC2 (so the far end does not
	// hear the room through the phone's mic — the AP uplink stream is mixed
	// with the local mic, so muting the phone alone does not silence it).
	e5MuteControls = []struct{ name, value string }{
		{e5MuteSpeaker, "on"},
		{e5MuteEarpiece, "on"},
		{e5MuteADCGain, "0,0"},
	}
)

// e5VoiceCall is one entry of the vendor voice observer's call list. Its
// direction uses ModemManager's words (outgoing / incoming) and its state
// the observer's own vocabulary (dialing, ringing-out, ringing-in, active,
// held, waiting).
type e5VoiceCall struct {
	ID        string `json:"id"`
	State     string `json:"state"`
	Reason    string `json:"reason"`
	Number    string `json:"number"`
	Direction string `json:"direction"`
}

type e5VoiceState struct {
	Active        bool          `json:"active"`
	Error         *string       `json:"error"`
	ObserverReady bool          `json:"observer_ready"`
	Calls         []e5VoiceCall `json:"calls"`
}

// mapVoiceObserverState translates the vendor observer's call state into
// SIMGate's vocabulary (dialing | alerting | ringing | active | held).
// "" means the observer state carries no live call we can represent.
func mapVoiceObserverState(s string) string {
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
	}
	return ""
}

// voiceCallReady matches a call's state in the voice observer against the
// phase in which its audio may be tapped.
//
// Outgoing calls are tapped from ringing-out (alerting) on: once the network
// starts alerting, the DSP switches to the ring-back profile and delivers the
// carrier ringback / colour ring-back tone / busy prompt on the voice capture
// path, so the phone hears them while the far end rings. The dialing phase is
// deliberately NOT tappable: taps opened while dialing run across that
// profile switch and come out either silent (no downlink yet) or dead with
// PCM EIO, and a tap that was open across the switch could not be re-opened
// during the rest of alerting. Opening after the switch delivers audio
// immediately (verified on the device: 16 s of ringback at RMS 2k-7k).
// Incoming calls are only tapped once answered, so the vendor's own ringing
// never reaches the phone.
func voiceCallReady(direction, state string) bool {
	switch direction {
	case "outgoing":
		return state == "ringing-out" || state == "active"
	case "incoming":
		return state == "active"
	}
	return false
}

func readE5VoiceState() (e5VoiceState, error) {
	b, err := os.ReadFile(e5VoiceStatusP)
	if err != nil {
		return e5VoiceState{}, err
	}
	return parseVoiceState(b)
}

func parseVoiceState(b []byte) (e5VoiceState, error) {
	var st e5VoiceState
	if err := json.Unmarshal(b, &st); err != nil {
		return e5VoiceState{}, err
	}
	return st, nil
}

func lookPath(candidates ...string) string {
	for _, c := range candidates {
		if _, err := os.Stat(c); err == nil {
			return c
		}
	}
	return ""
}

func amixerRun(args ...string) (string, error) {
	bin := lookPath(e5AmixerPath, "amixer")
	if bin == "" {
		return "", errors.New("amixer not found")
	}
	cmd := exec.Command(bin, append([]string{"-c", e5Card}, args...)...)
	out, err := cmd.CombinedOutput()
	s := strings.TrimSpace(string(out))
	if err != nil {
		return s, fmt.Errorf("amixer %s: %v (%s)", strings.Join(args, " "), err, s)
	}
	return s, nil
}

// amixerGet reads one control through its printed "values=" line (booleans as
// on/off, integers as "L,R"). Only controls of those two kinds are used here.
func amixerGet(name string) (string, error) {
	out, err := amixerRun("cget", "name="+name)
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, ": values=") {
			v := strings.TrimSpace(strings.TrimPrefix(line, ": values="))
			if v != "" {
				return v, nil
			}
		}
	}
	return "", fmt.Errorf("amixer cget %s: no value in %q", name, out)
}

func amixerSet(name, value string) error {
	_, err := amixerRun("cset", "name="+name, value)
	return err
}

// tapProc is one arecord/aplay child bound to a voice PCM front-end.
type tapProc struct {
	cmd     *exec.Cmd
	in      io.WriteCloser // aplay only
	out     io.ReadCloser  // arecord only
	exited  chan struct{}
	tag     string
	started time.Time
}

// age is how long the tap has been running (0 when nil).
func (t *tapProc) age() float64 {
	if t == nil {
		return 0
	}
	return time.Since(t.started).Seconds()
}

func (t *tapProc) stop() {
	if t == nil {
		return
	}
	// Close our end of the pipe first: the child sees EOF/SIGPIPE on its next
	// read/write instead of blocking forever on a full pipe.
	if t.in != nil {
		_ = t.in.Close()
	}
	if t.out != nil {
		_ = t.out.Close()
	}
	if t.cmd != nil && t.cmd.Process != nil {
		select {
		case <-t.exited:
		default:
			// SIGTERM lets the FE release its substream cleanly; SIGKILL can
			// leave the driver's substream flagged busy for a moment.
			_ = t.cmd.Process.Signal(syscall.SIGTERM)
			select {
			case <-t.exited:
			case <-time.After(600 * time.Millisecond):
				_ = t.cmd.Process.Kill()
				select {
				case <-t.exited:
				case <-time.After(1500 * time.Millisecond):
					audioDebugf("%s pid=%d still not reaped after SIGKILL", t.tag, t.cmd.Process.Pid)
				}
			}
		}
	}
	audioDebugf("%s stopped (ran %.2fs)", t.tag, t.age())
}

func startArecord() (*tapProc, error) {
	bin := lookPath(e5ArecordPath, "arecord")
	if bin == "" {
		return nil, errors.New("arecord not found")
	}
	cmd := exec.Command(bin, append([]string{"-D", e5DownDev}, append(e5PCMArgs, "-")...)...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("arecord pipe: %w", err)
	}
	cmd.Stderr = &lineWriter{prefix: "arecord"}
	if err := cmd.Start(); err != nil {
		audioDebugf("arecord start failed: %v", err)
		return nil, fmt.Errorf("arecord start: %w", err)
	}
	t := &tapProc{cmd: cmd, out: stdout, exited: make(chan struct{}), tag: "arecord", started: time.Now()}
	audioDebugf("arecord started pid=%d dev=%s", cmd.Process.Pid, e5DownDev)
	go func() { _ = cmd.Wait(); close(t.exited) }()
	return t, nil
}

func startAplay() (*tapProc, error) {
	bin := lookPath(e5AplayPath, "aplay")
	if bin == "" {
		return nil, errors.New("aplay not found")
	}
	cmd := exec.Command(bin, append([]string{"-D", e5UpDev}, append(e5PCMArgs, "-")...)...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("aplay pipe: %w", err)
	}
	cmd.Stderr = &lineWriter{prefix: "aplay"}
	if err := cmd.Start(); err != nil {
		audioDebugf("aplay start failed: %v", err)
		return nil, fmt.Errorf("aplay start: %w", err)
	}
	t := &tapProc{cmd: cmd, in: stdin, exited: make(chan struct{}), tag: "aplay", started: time.Now()}
	audioDebugf("aplay started pid=%d dev=%s", cmd.Process.Pid, e5UpDev)
	go func() { _ = cmd.Wait(); close(t.exited) }()
	return t, nil
}

// e5Audio is an AudioSession: Read yields downlink PCM from the modem, Write
// injects uplink PCM to the modem.
type e5Audio struct {
	id       uint64
	openedAt time.Time
	callID   string
	voiceMu  sync.Mutex
	mu       sync.Mutex
	down     *tapProc
	up       *tapProc
	// tapGen identifies the current set of taps: it is bumped when recycle
	// takes the taps down and again when new ones are spawned. A reader or
	// writer that saw its tap fail/missing under generation N only asks for a
	// recycle while the taps are still the ones it saw; once recycle has
	// replaced them the request is stale. Without this every waiter queued on
	// voiceMu during one recycle killed the freshly respawned taps in turn
	// (recAge=0.00s), looping for the rest of the call.
	tapGen     uint64
	saved      map[string]string
	closed     chan struct{}
	once       sync.Once
	buf        []byte
	scratch    []byte
	lastRec    time.Time
	stalls     int
	readBytes  int64
	writeBytes int64
	firstRead  bool
	firstWrite bool
	lastReadAt time.Time
}

func (a *e5Audio) logf(format string, args ...any) {
	audioDebugf("audio#%d call=%s "+format, append([]any{a.id, a.callID}, args...)...)
}

func (e *E5) OpenAudio(ctx context.Context, callID string) (AudioSession, error) {
	// The vendor voice observer (e5-voice-native) mirrors every ModemManager
	// call change into /run/e5-voice-audio/status.json: whether the voice
	// scene is active, and each live call's id, direction and state. Opening
	// the taps is driven by that file alone. Spawning mmcli on this path is
	// both slow (each call takes hundreds of ms here) and harmful: mmcli is
	// serialised with the call poller, and a per-40ms query loop used to
	// starve pollCalls for the whole ringing phase, so the phone never got
	// call.update events and a finished call left its taps running.
	//
	// Tappable phases:
	//   - outgoing call: ringing-out (alerting) and active, never dialing.
	//     The ring-back profile the DSP enters at alerting carries the
	//     carrier ringback / colour ring-back tone / busy prompt on the
	//     voice capture path, and a tap opened at that point keeps
	//     delivering it (verified on the device). Opening during dialing
	//     instead yields silence and then a dead tap (PCM EIO) at the
	//     profile switch. Once the call answers the DSP switches back to
	//     the call profile; a tap opened while ringing dies there and is
	//     recycled into a fresh one.
	//   - incoming call: only once active. Before that the scene carries the
	//     vendor's own ringing, which must not reach the phone. The scene
	//     can briefly be stale from the ringing profile right at answer, so
	//     after it looks ready we settle and look again before opening taps
	//     (opening in that window gets an immediate pcm_read EIO and a
	//     respawn storm).
	//
	// A call that ends before the scene ever lists it (instant reject, busy
	// line) is detected with one ModemManager query after a short grace so
	// the caller gets "通话已结束" instead of waiting out the deadline.
	t0 := time.Now()
	id := nextAudioID()
	deadline := time.Now().Add(6 * time.Second)
	cid, idOK := e5CallID(callID)

	look := func() (e5VoiceCall, bool, bool) {
		st, err := readE5VoiceState()
		if err != nil {
			return e5VoiceCall{}, false, false
		}
		for _, c := range st.Calls {
			if c.ID == cid {
				return c, true, st.Active && voiceCallReady(c.Direction, c.State)
			}
		}
		return e5VoiceCall{}, false, false
	}
	dir := ""
	mmcliAt := time.Time{}
	for {
		if time.Now().After(deadline) {
			audioDebugf("audio#%d call=%s audio path not ready after %dms (dir=%q)", id, callID, time.Since(t0).Milliseconds(), dir)
			return nil, fmt.Errorf("%w: 通话尚未接通", ErrNoAudio)
		}
		if idOK {
			vc, found, ready := look()
			if found {
				dir = vc.Direction
				if ready {
					audioDebugf("audio#%d call=%s path ready dir=%s state=%s (+%dms)", id, callID, dir, vc.State, time.Since(t0).Milliseconds())
					break
				}
			} else if time.Since(t0) >= 1200*time.Millisecond && time.Since(mmcliAt) >= 1200*time.Millisecond {
				// Not listed by the observer: either it has not caught up
				// yet or the call is already gone. One query tells.
				mmcliAt = time.Now()
				_, gone, _ := e.queryCall(ctx, e5CallPrefix+cid)
				if gone {
					audioDebugf("audio#%d call=%s ended before audio path was ready (+%dms)", id, callID, time.Since(t0).Milliseconds())
					return nil, fmt.Errorf("%w: 通话已结束", ErrNoAudio)
				}
			}
		} else if st, err := readE5VoiceState(); err == nil && st.Active {
			break
		}
		select {
		case <-ctx.Done():
			audioDebugf("audio#%d call=%s cancelled while waiting audio path (+%dms): %v", id, callID, time.Since(t0).Milliseconds(), ctx.Err())
			return nil, ctx.Err()
		case <-time.After(30 * time.Millisecond):
		}
	}
	// Let the scene settle, then confirm the call is still in a tappable
	// phase. Outgoing calls are already on the voice path while dialing, so
	// only a short settle is needed there.
	settle := 120 * time.Millisecond
	if dir == "outgoing" {
		settle = 60 * time.Millisecond
	}
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(settle):
	}
	if idOK {
		vc, found, ready := look()
		if !found || !ready {
			audioDebugf("audio#%d call=%s not ready after settle (found=%v dir=%q state=%q)", id, callID, found, dir, vc.State)
			return nil, fmt.Errorf("%w: 通话尚未稳定", ErrNoAudio)
		}
		if vc.Direction == "incoming" {
			// Incoming answer: the DSP re-applies its call profile; give the
			// scene a touch longer than an outgoing call that was already up.
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(60 * time.Millisecond):
			}
		}
	}
	a := &e5Audio{id: id, callID: callID, openedAt: time.Now(), saved: map[string]string{}, closed: make(chan struct{}), scratch: make([]byte, 4096)}
	if err := a.start(); err != nil {
		a.logf("start failed (+%dms): %v", time.Since(t0).Milliseconds(), err)
		a.Close()
		return nil, err
	}
	a.logf("opened (+%dms)", time.Since(t0).Milliseconds())
	return a, nil
}

// start saves the original mixer values, enables the two voice PCM switches,
// mutes the local transducers and launches both taps.
func (a *e5Audio) start() error {
	a.voiceMu.Lock()
	defer a.voiceMu.Unlock()
	// Read the five mixer controls concurrently: each amixer call is a fresh
	// process and five serial spawns would delay the first PCM frame.
	var wg sync.WaitGroup
	var savedMu sync.Mutex
	for _, name := range e5SavedControls {
		wg.Add(1)
		go func(name string) {
			defer wg.Done()
			if v, err := amixerGet(name); err == nil {
				savedMu.Lock()
				a.saved[name] = v
				savedMu.Unlock()
			}
		}(name)
	}
	wg.Wait()
	// Enabling uplink injection changes the modem's uplink source; enabling
	// capture exposes the downlink. Both are restored on Close.
	if err := amixerSet(e5SwitchCapC, "on"); err != nil {
		a.restoreLocked()
		return fmt.Errorf("%w: %v", ErrNoAudio, err)
	}
	if err := amixerSet(e5SwitchPCMPlay, "on"); err != nil {
		a.restoreLocked()
		return fmt.Errorf("%w: %v", ErrNoAudio, err)
	}
	// Mute the device's own output: the far end is heard on the phone. The
	// three controls are independent, so set them in parallel.
	for _, m := range e5MuteControls {
		wg.Add(1)
		go func(name, value string) {
			defer wg.Done()
			_ = amixerSet(name, value)
		}(m.name, m.value)
	}
	wg.Wait()
	if err := a.spawnLocked(); err != nil {
		return err
	}
	a.logf("mixer saved=%v switches=on taps spawned", a.saved)
	// The vendor voice daemon re-applies its call route on every call state
	// change (e.g. when the far end answers), which turns the local mutes
	// back off; keep them asserted for as long as this session is open.
	go a.guardMutes()
	return nil
}

// guardMutes re-asserts the three local-mute controls while the bridge
// session is open. The vendor voice scene rewrites VBC ADC2 DG Set (device
// mic), Speaker Mute and Earpiece Mute whenever the call state changes, so
// without this the phone's own speaker/mic would quietly rejoin the call:
// the room would hear the far end and the far end would hear the room even
// while the phone's mute/speaker controls say otherwise.
func (a *e5Audio) guardMutes() {
	t := time.NewTicker(250 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-a.closed:
			return
		case <-t.C:
		}
		a.voiceMu.Lock()
		if a.isClosed() || a.saved == nil {
			a.voiceMu.Unlock()
			return
		}
		var wg sync.WaitGroup
		for _, m := range e5MuteControls {
			wg.Add(1)
			go func(name, value string) {
				defer wg.Done()
				cur, err := amixerGet(name)
				if err == nil && cur == value {
					return
				}
				if serr := amixerSet(name, value); serr != nil {
					if !a.isClosed() {
						a.logf("guard: set %s=%s failed: %v", name, value, serr)
					}
					return
				}
				if !a.isClosed() {
					a.logf("guard: re-applied %s=%s (was %q)", name, value, cur)
				}
			}(m.name, m.value)
		}
		wg.Wait()
		a.voiceMu.Unlock()
	}
}

func (a *e5Audio) spawnLocked() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.down == nil {
		d, err := startArecord()
		if err != nil {
			a.logf("spawn arecord failed: %v", err)
			return err
		}
		a.down = d
	}
	if a.up == nil {
		u, err := startAplay()
		if err != nil {
			a.logf("spawn aplay failed: %v", err)
			return err
		}
		a.up = u
	}
	a.tapGen++
	return nil
}

func (a *e5Audio) restoreLocked() {
	// Order: restore local output gains/mutes, then close the PCM switches.
	for _, name := range []string{e5MuteADCGain, e5MuteSpeaker, e5MuteEarpiece} {
		if v, ok := a.saved[name]; ok {
			_ = amixerSet(name, v)
		}
	}
	for _, name := range []string{e5SwitchPCMPlay, e5SwitchCapC} {
		v := "off"
		if s, ok := a.saved[name]; ok && s != "" {
			v = s
		}
		_ = amixerSet(name, v)
	}
}

func (a *e5Audio) isClosed() bool {
	select {
	case <-a.closed:
		return true
	default:
		return false
	}
}

// recycle closes both taps, toggles the switches off/on (a fresh voice scene
// start is what clears a wedged tap after the DSP re-applies its profile at
// answer) and reopens them. gen is the tapGen the caller observed broken; if
// the taps have already been replaced since (another goroutine recycled while
// this one waited on voiceMu) the request is stale and ignored.
func (a *e5Audio) recycle(gen uint64, reason string) {
	if a.isClosed() {
		return
	}
	a.voiceMu.Lock()
	defer a.voiceMu.Unlock()
	if a.isClosed() {
		return
	}
	a.mu.Lock()
	if a.tapGen != gen {
		tapGen := a.tapGen
		a.mu.Unlock()
		a.logf("recycle(%s) ignored: stale gen=%d taps now gen=%d", reason, gen, tapGen)
		return
	}
	now := time.Now()
	if now.Sub(a.lastRec) < 600*time.Millisecond {
		a.mu.Unlock()
		// Another goroutine already recycled the taps a moment ago; let
		// that respawn stand instead of toggling the switches again
		// (concurrent toggles leave the FE returning EINVAL on open).
		a.logf("recycle(%s) throttled", reason)
		time.Sleep(120 * time.Millisecond)
		return
	}
	a.lastRec = now
	a.stalls++
	stalls := a.stalls
	down, up := a.down, a.up
	a.down, a.up = nil, nil
	a.tapGen++
	a.mu.Unlock()
	a.logf("recycle #%d: %s recAge=%.2fs playAge=%.2fs read=%dB write=%dB",
		stalls, reason, down.age(), up.age(), a.readBytes, a.writeBytes)
	if down != nil {
		down.stop()
	}
	if up != nil {
		up.stop()
	}
	_ = amixerSet(e5SwitchCapC, "off")
	_ = amixerSet(e5SwitchPCMPlay, "off")
	// Progressive delay: the DSP needs a moment to settle after a profile
	// switch; hammering the switches every 400 ms wedges the voice scene.
	delay := 350*time.Millisecond + time.Duration(min(stalls, 4))*150*time.Millisecond
	time.Sleep(delay)
	if a.isClosed() {
		return
	}
	_ = amixerSet(e5SwitchCapC, "on")
	_ = amixerSet(e5SwitchPCMPlay, "on")
	_ = amixerSet(e5MuteSpeaker, "on")
	_ = amixerSet(e5MuteEarpiece, "on")
	_ = amixerSet(e5MuteADCGain, "0,0")
	if err := a.spawnLocked(); err != nil {
		a.logf("recycle respawn failed: %v", err)
		return
	}
	a.logf("recycle respawned")
}

// Read returns downlink PCM. Silent data still flows while the call is up; a
// read that produces nothing for e5TapStall means the tap wedged and is
// recycled rather than surfaced as an error.
func (a *e5Audio) Read(p []byte) (int, error) {
	return a.ReadContext(context.Background(), p)
}

// ReadContext is Read bounded by the caller's context so a downlink HTTP
// handler whose phone disconnected exits promptly instead of lingering in
// the recycle loop and racing a newer /audio/out request for the taps.
func (a *e5Audio) ReadContext(ctx context.Context, p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	const stall = 1500 * time.Millisecond
	missing := 0
	for {
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		if len(a.buf) > 0 {
			n := copy(p, a.buf)
			a.buf = a.buf[n:]
			return n, nil
		}
		if a.isClosed() {
			return 0, io.EOF
		}
		a.mu.Lock()
		down := a.down
		gen := a.tapGen
		a.mu.Unlock()
		if down == nil {
			// recycle() owns respawning (under voiceMu); never spawn a second
			// arecord here, two concurrent taps make the FE return EINVAL.
			missing++
			if missing >= 6 {
				missing = 0
				a.recycle(gen, "downlink tap missing")
			}
			select {
			case <-a.closed:
				return 0, io.EOF
			case <-ctx.Done():
				return 0, ctx.Err()
			case <-time.After(50 * time.Millisecond):
				continue
			}
		}
		missing = 0
		if f, ok := down.out.(interface{ SetReadDeadline(time.Time) error }); ok {
			_ = f.SetReadDeadline(time.Now().Add(stall))
		}
		n, err := down.out.Read(a.scratch)
		if n > 0 {
			a.readBytes += int64(n)
			if !a.firstRead {
				a.firstRead = true
				a.logf("first downlink PCM %dB after %.2fs (rec run %.2fs)", n, time.Since(a.openedAt).Seconds(), down.age())
			}
			a.buf = append(a.buf[:0], a.scratch[:n]...)
			continue
		}
		if a.isClosed() {
			return 0, io.EOF
		}
		if err != nil {
			if ctx.Err() != nil {
				return 0, ctx.Err()
			}
			a.logf("Read: %v after %.2fs rec run (total %dB)", err, down.age(), a.readBytes)
			if os.IsTimeout(err) {
				a.recycle(gen, "downlink silent 1.5s")
			} else {
				a.recycle(gen, fmt.Sprintf("downlink: %v", err))
			}
			if ctx.Err() != nil {
				return 0, ctx.Err()
			}
			select {
			case <-a.closed:
				return 0, io.EOF
			case <-ctx.Done():
				return 0, ctx.Err()
			case <-time.After(100 * time.Millisecond):
			}
		}
	}
}

// Write sends uplink PCM to the modem. A playback tap that stops accepting
// data (deadline or broken pipe) is recycled and the write retried.
func (a *e5Audio) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	total := 0
	missing := 0
	for total < len(p) {
		if a.isClosed() {
			return total, io.ErrClosedPipe
		}
		a.mu.Lock()
		up := a.up
		gen := a.tapGen
		a.mu.Unlock()
		if up == nil {
			missing++
			if missing >= 6 {
				missing = 0
				a.recycle(gen, "uplink tap missing")
			}
			select {
			case <-a.closed:
				return total, io.ErrClosedPipe
			case <-time.After(50 * time.Millisecond):
				continue
			}
		}
		missing = 0
		if f, ok := up.in.(interface{ SetWriteDeadline(time.Time) error }); ok {
			_ = f.SetWriteDeadline(time.Now().Add(1200 * time.Millisecond))
		}
		n, err := up.in.Write(p[total:])
		total += n
		if err == nil {
			a.writeBytes += int64(n)
			if !a.firstWrite {
				a.firstWrite = true
				a.logf("first uplink PCM %dB", n)
			}
			continue
		}
		if a.isClosed() {
			return total, io.ErrClosedPipe
		}
		a.logf("Write: %v after %.2fs play run (total %dB)", err, up.age(), a.writeBytes)
		a.recycle(gen, fmt.Sprintf("uplink: %v", err))
	}
	return total, nil
}

func (a *e5Audio) Close() error {
	a.once.Do(func() {
		t0 := time.Now()
		a.logf("closing: read=%dB write=%dB stalls=%d", a.readBytes, a.writeBytes, a.stalls)
		close(a.closed)
		a.voiceMu.Lock()
		defer a.voiceMu.Unlock()
		a.mu.Lock()
		down, up := a.down, a.up
		a.down, a.up = nil, nil
		a.mu.Unlock()
		if down != nil {
			down.stop()
		}
		if up != nil {
			up.stop()
		}
		a.restoreLocked()
		a.logf("closed in %dms", time.Since(t0).Milliseconds())
	})
	return nil
}
