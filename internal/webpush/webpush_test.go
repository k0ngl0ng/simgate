package webpush

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"testing"
	"time"
)

// TestEncryptRoundTrip decrypts an Encrypt() output the way a user agent does
// (RFC 8291): ECDH with the ephemeral key from the header, HKDF over the auth
// secret, AES-128-GCM with the record nonce, and the 0x02 last-record pad.
func TestEncryptRoundTrip(t *testing.T) {
	curve := ecdh.P256()
	ua, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	auth := make([]byte, 16)
	if _, err := rand.Read(auth); err != nil {
		t.Fatal(err)
	}
	var sub Subscription
	sub.Endpoint = "https://web.push.apple.com/test"
	sub.Keys.P256dh = base64.RawURLEncoding.EncodeToString(ua.PublicKey().Bytes())
	sub.Keys.Auth = base64.RawURLEncoding.EncodeToString(auth)

	payload := []byte(`{"title":"来电 · 13800138000","body":"畅行60","tag":"call-7"}`)
	body, err := Encrypt(sub, payload)
	if err != nil {
		t.Fatal(err)
	}
	if len(body) < 16+4+1+65+16 {
		t.Fatalf("body too short: %d", len(body))
	}
	salt := body[:16]
	rs := binary.BigEndian.Uint32(body[16:20])
	idlen := int(body[20])
	if rs != 4096 || idlen != 65 {
		t.Fatalf("header rs=%d idlen=%d", rs, idlen)
	}
	asPubBytes := body[21 : 21+idlen]
	ct := body[21+idlen:]
	asPub, err := curve.NewPublicKey(asPubBytes)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := ua.ECDH(asPub)
	if err != nil {
		t.Fatal(err)
	}
	keyInfo := append([]byte("WebPush: info\x00"), ua.PublicKey().Bytes()...)
	keyInfo = append(keyInfo, asPubBytes...)
	ikm := hkdf(auth, shared, keyInfo, 32)
	prk := hkdfExtract(salt, ikm)
	cek := hkdfExpand(prk, []byte("Content-Encoding: aes128gcm\x00"), 16)
	nonce := hkdfExpand(prk, []byte("Content-Encoding: nonce\x00"), 12)
	blk, err := aes.NewCipher(cek)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(blk)
	if err != nil {
		t.Fatal(err)
	}
	plain, err := gcm.Open(nil, nonce, ct, nil)
	if err != nil {
		t.Fatalf("decrypt: %v", err)
	}
	if len(plain) == 0 || plain[len(plain)-1] != 0x02 {
		t.Fatalf("missing last-record delimiter: %q", plain)
	}
	if !bytes.Equal(plain[:len(plain)-1], payload) {
		t.Fatalf("payload mismatch: %q", plain)
	}
}

func TestVAPIDHeader(t *testing.T) {
	k, err := LoadOrCreateKey(t.TempDir() + "/vapid.key")
	if err != nil {
		t.Fatal(err)
	}
	pub, err := DecodeKey(k.Public())
	if err != nil || len(pub) != 65 || pub[0] != 0x04 {
		t.Fatalf("public key: len=%d err=%v", len(pub), err)
	}
	h, err := k.vapidHeader("https://web.push.apple.com/abc", "mailto:sim@example.com", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix([]byte(h), []byte("vapid t=")) {
		t.Fatalf("header: %s", h)
	}
}
