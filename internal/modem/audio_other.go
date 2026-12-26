//go:build !linux

package modem

import "context"

// AudioAvailable is always false outside Linux (no arecord/aplay).
func (a *AT) AudioAvailable() bool { return false }

// OpenAudio has no PCM transport outside Linux.
func (a *AT) OpenAudio(ctx context.Context, callID string) (AudioSession, error) {
	return nil, ErrNoAudio
}
