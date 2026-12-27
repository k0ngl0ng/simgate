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
// the stock DSP scene uses). Taps opened before the call is answered are left
// without data when the DSP re-applies its NB -> WB profile at answer, so we
// open them only once status.json reports the scene active and recycle them
// (switches off, taps closed, switches on, taps reopened) if a tap goes quiet
// or its child exits.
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
)

type e5VoiceState struct {
	Active bool    `json:"active"`
	Error  *string `json:"error"`
}

func readE5VoiceState() (e5VoiceState, error) {
	var st e5VoiceState
	b, err := os.ReadFile(e5VoiceStatusP)
	if err != nil {
		return st, err
	}
	if err := json.Unmarshal(b, &st); err != nil {
		return st, err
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
	id        uint64
	openedAt  time.Time
	callID    string
	voiceMu   sync.Mutex
	mu        sync.Mutex
	down      *tapProc
	up        *tapProc
	saved     map[string]string
	closed    chan struct{}
	once      sync.Once
	buf       []byte
	scratch   []byte
	lastRec   time.Time
	stalls    int
	readBytes int64
	writeBytes int64
	firstRead bool
	firstWrite bool
	lastReadAt time.Time
}

func (a *e5Audio) logf(format string, args ...any) {
	audioDebugf("audio#%d call=%s "+format, append([]any{a.id, a.callID}, args...)...)
}

func (e *E5) OpenAudio(ctx context.Context, callID string) (AudioSession, error) {
	// Wait for both the modem call state and the vendor voice scene: for an
	// incoming call answered through CallKit the app requests audio while the
	// device is still finishing ringing->active, so status.json can briefly
	// report the scene active (or stale from the ringing profile) before the
	// DSP switches to the call profile. Opening the taps in that window gets
	// an immediate pcm_read EIO and a respawn storm, so require the call
	// itself to be active, then re-check the scene after a short settle.
	t0 := time.Now()
	id := nextAudioID()
	deadline := time.Now().Add(6 * time.Second)
	idOK := false
	if cid, ok := e5CallID(callID); ok {
		idOK = true
		path := e5CallPrefix + cid
		for {
			if time.Now().After(deadline) {
				audioDebugf("audio#%d call=%s call not active after %dms", id, callID, time.Since(t0).Milliseconds())
				return nil, fmt.Errorf("%w: 通话尚未接通", ErrNoAudio)
			}
			if c, gone, ok := e.queryCall(ctx, path); gone {
				audioDebugf("audio#%d call=%s call ended while waiting (+%dms)", id, callID, time.Since(t0).Milliseconds())
				return nil, fmt.Errorf("%w: 通话已结束", ErrNoAudio)
			} else if ok && c.State == "active" {
				break
			}
			select {
			case <-ctx.Done():
				audioDebugf("audio#%d call=%s cancelled while waiting call active (+%dms): %v", id, callID, time.Since(t0).Milliseconds(), ctx.Err())
				return nil, ctx.Err()
			case <-time.After(60 * time.Millisecond):
			}
		}
	}
	for {
		if st, err := readE5VoiceState(); err == nil && st.Active {
			audioDebugf("audio#%d call=%s voice scene active (+%dms)", id, callID, time.Since(t0).Milliseconds())
			break
		}
		if time.Now().After(deadline) {
			audioDebugf("audio#%d call=%s voice scene NOT active after %dms", id, callID, time.Since(t0).Milliseconds())
			return nil, fmt.Errorf("%w: 通话尚未接通（语音场景未激活）", ErrNoAudio)
		}
		select {
		case <-ctx.Done():
			audioDebugf("audio#%d call=%s cancelled while waiting voice scene (+%dms): %v", id, callID, time.Since(t0).Milliseconds(), ctx.Err())
			return nil, ctx.Err()
		case <-time.After(25 * time.Millisecond):
		}
	}
	if idOK {
		// Let the ringing->active DSP profile settle, then make sure both the
		// call and the voice scene are still active before opening taps.
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(120 * time.Millisecond):
		}
		c, gone, ok := e.queryCall(ctx, e5CallPrefix+strings.TrimPrefix(callID, e5CallPrefix))
		st, serr := readE5VoiceState()
		if gone || (ok && c.State != "active") || serr != nil || !st.Active {
			audioDebugf("audio#%d call=%s not stable after settle (gone=%v state=%q voice=%v err=%v)", id, callID, gone, c.State, st.Active, serr)
			return nil, fmt.Errorf("%w: 通话尚未稳定", ErrNoAudio)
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
	mutes := []struct{ name, value string }{
		{e5MuteSpeaker, "on"},
		{e5MuteEarpiece, "on"},
		{e5MuteADCGain, "0,0"},
	}
	for _, m := range mutes {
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
	return nil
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
// answer) and reopens them.
func (a *e5Audio) recycle(reason string) {
	if a.isClosed() {
		return
	}
	a.voiceMu.Lock()
	defer a.voiceMu.Unlock()
	if a.isClosed() {
		return
	}
	a.mu.Lock()
	now := time.Now()
	if now.Sub(a.lastRec) < 600*time.Millisecond {
		a.mu.Unlock()
		// Another goroutine is already recycling the taps; let it finish
		// instead of toggling the switches again (concurrent toggles leave
		// the FE returning EINVAL on open).
		a.logf("recycle(%s) throttled", reason)
		time.Sleep(120 * time.Millisecond)
		return
	}
	a.lastRec = now
	a.stalls++
	stalls := a.stalls
	down, up := a.down, a.up
	a.down, a.up = nil, nil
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
		a.mu.Unlock()
		if down == nil {
			// recycle() owns respawning (under voiceMu); never spawn a second
			// arecord here, two concurrent taps make the FE return EINVAL.
			missing++
			if missing >= 6 {
				missing = 0
				a.recycle("downlink tap missing")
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
				a.recycle("downlink silent 1.5s")
			} else {
				a.recycle(fmt.Sprintf("downlink: %v", err))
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
		a.mu.Unlock()
		if up == nil {
			missing++
			if missing >= 6 {
				missing = 0
				a.recycle("uplink tap missing")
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
		a.recycle(fmt.Sprintf("uplink: %v", err))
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
