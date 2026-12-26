//go:build linux

package modem

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"sync"
)

// AudioAvailable reports whether an ALSA capture/playback pair is configured.
func (a *AT) AudioAvailable() bool {
	return a.cfg.AudioIn != "" && a.cfg.AudioOut != ""
}

// OpenAudio spawns arecord / aplay as the PCM transport for the voice path.
// Device names are ALSA identifiers, e.g. "default" or "hw:0,0".
func (a *AT) OpenAudio(ctx context.Context, callID string) (AudioSession, error) {
	if a.cfg.AudioIn == "" || a.cfg.AudioOut == "" {
		return nil, ErrNoAudio
	}
	rate := a.cfg.SampleRate
	if rate == 0 {
		rate = 8000
	}
	rec := exec.Command("arecord", "-q", "-D", a.cfg.AudioIn, "-f", "S16_LE", "-r", strconv.Itoa(rate), "-c", "1", "-t", "raw")
	stdout, err := rec.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("audio: arecord pipe: %w", err)
	}
	if err := rec.Start(); err != nil {
		return nil, fmt.Errorf("audio: arecord start: %w", err)
	}
	play := exec.Command("aplay", "-q", "-D", a.cfg.AudioOut, "-f", "S16_LE", "-r", strconv.Itoa(rate), "-c", "1", "-t", "raw")
	stdin, err := play.StdinPipe()
	if err != nil {
		_ = rec.Process.Kill()
		return nil, fmt.Errorf("audio: aplay pipe: %w", err)
	}
	if err := play.Start(); err != nil {
		_ = rec.Process.Kill()
		return nil, fmt.Errorf("audio: aplay start: %w", err)
	}
	return &execAudio{rec: rec, play: play, out: stdout, in: stdin}, nil
}

type execAudio struct {
	rec  *exec.Cmd
	play *exec.Cmd
	out  io.ReadCloser
	in   io.WriteCloser
	once sync.Once
}

func (e *execAudio) Read(p []byte) (int, error)  { return e.out.Read(p) }
func (e *execAudio) Write(p []byte) (int, error) { return e.in.Write(p) }

func (e *execAudio) Close() error {
	var err error
	e.once.Do(func() {
		if e.in != nil {
			_ = e.in.Close()
		}
		if e.out != nil {
			_ = e.out.Close()
		}
		if e.rec != nil && e.rec.Process != nil {
			_ = e.rec.Process.Kill()
			_ = e.rec.Wait()
		}
		if e.play != nil && e.play.Process != nil {
			_ = e.play.Process.Kill()
			_ = e.play.Wait()
		}
	})
	if errors.Is(err, nil) {
		return nil
	}
	return err
}
