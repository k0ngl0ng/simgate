// Package audioframe implements SIMGate's end-to-end encrypted, framed voice
// PCM transport (audio v2).
//
// Wire format (one frame per write; big endian):
//
//	offset  size  field
//	0       1     type     (1 = PCM S16LE, 8 kHz mono)
//	1       4     seq      (uint32, starts at 1, strictly increasing per stream)
//	5       4     ts       (uint32, unix milliseconds truncated)
//	9       2     len      (uint16, payload bytes, 2..MaxPayload)
//	11      4     prefix   (random per stream, part of the nonce)
//	15      len   ciphertext (AES-256-GCM, AAD = bytes 0..14)
//	15+len  16    tag
//
// Nonce (12 bytes) = prefix(4) || 0x00000000(4) || seq(4). prefix is random per
// stream so a reconnecting stream can restart seq at 1 without ever reusing a
// nonce. Keys are derived per direction from the client's bearer token:
//
//	key = HKDF-SHA256(ikm = hex(sha256(token)), salt = "simgate-audio/v2/"+deviceID, info = dir)
//
// where dir is "out" (device -> client downlink) or "in" (client -> device
// uplink). The device only stores sha256(token), so both ends can compute it
// without persisting the raw token or an extra key.
package audioframe

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	// Version is the value clients pass as ?enc= on the audio endpoints.
	Version = "v2"

	TypePCM = 1

	HeaderLen  = 15
	TagLen     = 16
	NonceLen   = 12
	MaxPayload = 1280 // 80 ms of 8 kHz S16LE
	MinPayload = 2
)

// ErrTruncated means more bytes are needed before a full frame can be parsed.
var ErrTruncated = errors.New("audioframe: truncated frame")

// DeriveKey derives the 32-byte AES-256-GCM key for one direction.
// tokenHashHex is the hex SHA-256 of the client's bearer token as stored in
// state.json (and recomputable by the client from its token).
func DeriveKey(tokenHashHex, deviceID, dir string) []byte {
	if dir != "in" && dir != "out" {
		panic("audioframe: bad direction " + dir)
	}
	key, err := hkdf.Key(sha256.New, []byte(tokenHashHex), []byte("simgate-audio/v2/"+deviceID), dir, 32)
	if err != nil {
		// hkdf.Key only fails on absurd key lengths; keep the signature panic-free.
		panic(err)
	}
	return key
}

func nonceFor(prefix [4]byte, seq uint32) [NonceLen]byte {
	var n [NonceLen]byte
	copy(n[0:4], prefix[:])
	binary.BigEndian.PutUint32(n[8:12], seq)
	return n
}

// Seal encodes and encrypts one PCM payload into a complete frame.
func Seal(key []byte, seq, ts uint32, prefix [4]byte, payload []byte) ([]byte, error) {
	if len(payload) < MinPayload || len(payload) > MaxPayload || len(payload)%2 != 0 {
		return nil, fmt.Errorf("audioframe: bad payload length %d", len(payload))
	}
	if len(key) != 32 {
		return nil, fmt.Errorf("audioframe: bad key length %d", len(key))
	}
	gcm, err := newGCM(key)
	if err != nil {
		return nil, err
	}
	out := make([]byte, HeaderLen, HeaderLen+len(payload)+TagLen)
	out[0] = TypePCM
	binary.BigEndian.PutUint32(out[1:5], seq)
	binary.BigEndian.PutUint32(out[5:9], ts)
	binary.BigEndian.PutUint16(out[9:11], uint16(len(payload)))
	copy(out[11:15], prefix[:])
	nonce := nonceFor(prefix, seq)
	return gcm.Seal(out, nonce[:], payload, out[:HeaderLen]), nil
}

// ParsedFrame is the plaintext of one verified frame.
type ParsedFrame struct {
	Seq     uint32
	TS      uint32
	Payload []byte
}

// PeekFrame reports the total size of the frame at the start of b, if b holds
// a complete frame. It does not decrypt.
func PeekFrame(b []byte) (total int, err error) {
	if len(b) < HeaderLen {
		return 0, ErrTruncated
	}
	if b[0] != TypePCM {
		return 0, fmt.Errorf("audioframe: unknown frame type %d", b[0])
	}
	n := int(binary.BigEndian.Uint16(b[9:11]))
	if n < MinPayload || n > MaxPayload || n%2 != 0 {
		return 0, fmt.Errorf("audioframe: bad frame length %d", n)
	}
	total = HeaderLen + n + TagLen
	if len(b) < total {
		return 0, ErrTruncated
	}
	return total, nil
}

// Open decrypts one complete frame (exactly the bytes returned by PeekFrame)
// and authenticates its header.
func Open(key, frame []byte) (ParsedFrame, error) {
	var f ParsedFrame
	if len(key) != 32 {
		return f, fmt.Errorf("audioframe: bad key length %d", len(key))
	}
	total, err := PeekFrame(frame)
	if err != nil {
		return f, err
	}
	if len(frame) != total {
		return f, fmt.Errorf("audioframe: frame size %d, want %d", len(frame), total)
	}
	gcm, err := newGCM(key)
	if err != nil {
		return f, err
	}
	var prefix [4]byte
	copy(prefix[:], frame[11:15])
	seq := binary.BigEndian.Uint32(frame[1:5])
	ts := binary.BigEndian.Uint32(frame[5:9])
	nonce := nonceFor(prefix, seq)
	pt, err := gcm.Open(nil, nonce[:], frame[HeaderLen:], frame[:HeaderLen])
	if err != nil {
		return f, errors.New("audioframe: authentication failed")
	}
	f.Seq = seq
	f.TS = ts
	f.Payload = pt
	return f, nil
}

func newGCM(key []byte) (cipher.AEAD, error) {
	blk, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(blk)
}

// RandomPrefix returns the 4-byte per-stream nonce prefix.
func RandomPrefix() [4]byte {
	var p [4]byte
	if _, err := rand.Read(p[:]); err != nil {
		panic("audioframe: crypto/rand failed: " + err.Error())
	}
	return p
}

// Reader decodes a sequential stream of frames (e.g. the downlink GET body or
// the body of one uplink POST). It enforces strictly increasing seq so a
// replayed or reordered frame is rejected.
type Reader struct {
	key     []byte
	buf     []byte
	lastSeq uint32
}

func NewReader(key []byte) *Reader { return &Reader{key: key} }

// Buffered reports the number of undecoded bytes left (a non-zero value at
// end of stream means the final frame was truncated).
func (r *Reader) Buffered() int { return len(r.buf) }

// Feed appends bytes from the stream and returns all frames that are complete
// after the append. Payload slices are freshly allocated.
func (r *Reader) Feed(p []byte) ([]ParsedFrame, error) {
	if len(p) > 0 {
		r.buf = append(r.buf, p...)
		if len(r.buf) > MaxPayload+HeaderLen+TagLen+MaxPayload {
			return nil, errors.New("audioframe: stream buffer overflow")
		}
	}
	var out []ParsedFrame
	for len(r.buf) > 0 {
		total, err := PeekFrame(r.buf)
		if errors.Is(err, ErrTruncated) {
			break
		}
		if err != nil {
			return out, err
		}
		f, err := Open(r.key, r.buf[:total])
		if err != nil {
			return out, err
		}
		if f.Seq <= r.lastSeq {
			return out, fmt.Errorf("audioframe: non-monotonic seq %d after %d", f.Seq, r.lastSeq)
		}
		r.lastSeq = f.Seq
		r.buf = r.buf[total:]
		out = append(out, f)
	}
	if len(r.buf) == 0 && cap(r.buf) > 8192 {
		r.buf = nil
	}
	return out, nil
}

// Writer encodes PCM chunks into a frame stream. seq is assigned 1,2,... and
// payloads larger than MaxPayload are split into several frames.
type Writer struct {
	key    []byte
	prefix [4]byte
	seq    uint32
	out    func([]byte) error
}

// NewWriter starts a new outbound stream with a fresh random nonce prefix.
// The returned *Writer is not safe for concurrent use.
func NewWriter(key []byte, emit func(frame []byte) error) *Writer {
	return &Writer{key: key, prefix: RandomPrefix(), out: emit}
}

// WritePCM seals payload (even length; an odd trailing byte is dropped) and
// emits it as one or more frames of at most MaxPayload bytes. ts is Unix
// milliseconds (truncated to uint32).
func (w *Writer) WritePCM(payload []byte, ts uint32) error {
	if len(payload)%2 != 0 {
		payload = payload[:len(payload)-1]
	}
	for len(payload) >= MinPayload {
		n := len(payload)
		if n > MaxPayload {
			n = MaxPayload
		}
		w.seq++
		frame, err := Seal(w.key, w.seq, ts, w.prefix, payload[:n])
		if err != nil {
			return err
		}
		if err := w.out(frame); err != nil {
			return err
		}
		payload = payload[n:]
	}
	return nil
}

// Seq returns the last sequence number emitted (0 before the first frame).
func (w *Writer) Seq() uint32 { return w.seq }
