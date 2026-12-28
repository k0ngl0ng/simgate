package audioframe

import (
	"bytes"
	"encoding/hex"
	"testing"
)

func TestSealOpenRoundTrip(t *testing.T) {
	key := DeriveKey("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "58db19c4", "out")
	frame, err := Seal(key, 7, 123456, [4]byte{0xde, 0xad, 0xbe, 0xef}, []byte{1, 2, 3, 4, 5, 6})
	if err != nil {
		t.Fatal(err)
	}
	if len(frame) != HeaderLen+6+TagLen {
		t.Fatalf("frame len = %d", len(frame))
	}
	f, err := Open(key, frame)
	if err != nil {
		t.Fatal(err)
	}
	if f.Seq != 7 || f.TS != 123456 || !bytes.Equal(f.Payload, []byte{1, 2, 3, 4, 5, 6}) {
		t.Fatalf("decoded mismatch: %+v", f)
	}

	// Wrong key fails authentication.
	bad := DeriveKey("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "58db19c4", "out")
	if _, err := Open(bad, frame); err == nil {
		t.Fatal("wrong key should fail")
	}
	// Tampered header/ciphertext fails.
	tampered := append([]byte(nil), frame...)
	tampered[20] ^= 0x01
	if _, err := Open(key, tampered); err == nil {
		t.Fatal("tampered frame should fail")
	}
	// Direction separation: "in" key cannot open an "out" frame.
	inKey := DeriveKey("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "58db19c4", "in")
	if _, err := Open(inKey, frame); err == nil {
		t.Fatal("direction keys must differ")
	}
}

func TestDeriveKeyStable(t *testing.T) {
	a := DeriveKey("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "dev1", "in")
	b := DeriveKey("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "dev1", "in")
	c := DeriveKey("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "dev2", "in")
	if !bytes.Equal(a, b) || bytes.Equal(a, c) {
		t.Fatal("key derivation not stable / not device-bound")
	}
	// Known-answer vector shared with internal/webui/static/audio_v2.js tests.
	const tokHash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	frame, err := Seal(DeriveKey(tokHash, "58db19c4", "out"), 1, 1000, [4]byte{0x11, 0x22, 0x33, 0x44}, []byte{0x10, 0x00, 0xf0, 0xff})
	if err != nil {
		t.Fatal(err)
	}
	const want = "0100000001000003e8000411223344fe244383e91385d80e689327c5dd5cca8262d307"
	if got := hex.EncodeToString(frame); got != want {
		t.Fatalf("KAT frame = %s, want %s (must match internal/webui/static/audio_v2.js + iOS CryptoKit)", got, want)
	}
}

func TestReaderFeedAndSeq(t *testing.T) {
	key := DeriveKey("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "dev", "in")
	var frames [][]byte
	w := NewWriter(key, func(f []byte) error {
		frames = append(frames, append([]byte(nil), f...))
		return nil
	})
	// First chunk 640 bytes (one frame), then 1900 bytes split into MaxPayload(1280) + 620.
	p1 := bytes.Repeat([]byte{0x34, 0x12}, 320)
	p2 := bytes.Repeat([]byte{0x78, 0x56}, 950)
	if err := w.WritePCM(p1, 1); err != nil {
		t.Fatal(err)
	}
	if err := w.WritePCM(p2, 2); err != nil {
		t.Fatal(err)
	}
	if w.Seq() != 3 {
		t.Fatalf("seq = %d, want 3 (1900B splits into 1280 + 620)", w.Seq())
	}

	// Shove all frames into the reader byte-by-byte in awkward splits.
	var stream []byte
	for _, f := range frames {
		stream = append(stream, f...)
	}
	r := NewReader(key)
	var got []ParsedFrame
	for i := 0; i < len(stream); i += 7 {
		end := min(i+7, len(stream))
		fs, err := r.Feed(stream[i:end])
		if err != nil {
			t.Fatalf("feed at %d: %v", i, err)
		}
		got = append(got, fs...)
	}
	if len(got) != 3 {
		t.Fatalf("got %d frames, want 3", len(got))
	}
	if got[0].Seq != 1 || got[1].Seq != 2 || got[2].Seq != 3 {
		t.Fatalf("seqs = %d,%d,%d", got[0].Seq, got[1].Seq, got[2].Seq)
	}
	if !bytes.Equal(got[0].Payload, p1) || !bytes.Equal(got[1].Payload, p2[:MaxPayload]) || !bytes.Equal(got[2].Payload, p2[MaxPayload:]) {
		t.Fatal("payload mismatch")
	}

	// Replaying a frame is rejected.
	r2 := NewReader(key)
	if _, err := r2.Feed(frames[0]); err != nil {
		t.Fatal(err)
	}
	if _, err := r2.Feed(frames[0]); err == nil {
		t.Fatal("replayed seq should be rejected")
	}
}

func TestBadPayload(t *testing.T) {
	key := DeriveKey("cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", "dev", "out")
	if _, err := Seal(key, 1, 0, [4]byte{}, []byte{1}); err == nil {
		t.Fatal("odd payload should be rejected")
	}
	big := make([]byte, MaxPayload+2)
	if _, err := Seal(key, 1, 0, [4]byte{}, big); err == nil {
		t.Fatal("oversize payload should be rejected")
	}
}
