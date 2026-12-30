// Package webpush implements Web Push delivery (RFC 8030) with VAPID (RFC 8292)
// and aes128gcm payload encryption (RFC 8291) using only the standard library.
//
// The device sends notifications straight to the browser push services
// (web.push.apple.com for Safari / home-screen web apps, fcm.googleapis.com
// for Chrome): no Apple Developer account and no extra server are involved.
package webpush

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Subscription is what PushManager.subscribe().toJSON() hands to the server.
type Subscription struct {
	Endpoint string `json:"endpoint"`
	Keys     struct {
		P256dh string `json:"p256dh"`
		Auth   string `json:"auth"`
	} `json:"keys"`
}

// Key is the server's VAPID signing key (ES256, P-256).
type Key struct {
	priv *ecdsa.PrivateKey
}

// LoadOrCreateKey reads a PKCS#8 VAPID key from path, generating and saving
// one (0600) when the file does not exist yet.
func LoadOrCreateKey(path string) (*Key, error) {
	b, err := os.ReadFile(path)
	if err == nil {
		der, derr := base64.StdEncoding.DecodeString(strings.TrimSpace(string(b)))
		if derr != nil {
			return nil, fmt.Errorf("vapid key: %w", derr)
		}
		pk, perr := x509.ParsePKCS8PrivateKey(der)
		if perr != nil {
			return nil, fmt.Errorf("vapid key: %w", perr)
		}
		ec, ok := pk.(*ecdsa.PrivateKey)
		if !ok {
			return nil, errors.New("vapid key: not an ECDSA key")
		}
		return &Key{priv: ec}, nil
	}
	if !os.IsNotExist(err) {
		return nil, err
	}
	ec, gerr := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if gerr != nil {
		return nil, gerr
	}
	der, merr := x509.MarshalPKCS8PrivateKey(ec)
	if merr != nil {
		return nil, merr
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	if err := os.WriteFile(path, []byte(base64.StdEncoding.EncodeToString(der)+"\n"), 0o600); err != nil {
		return nil, err
	}
	return &Key{priv: ec}, nil
}

// Public returns the applicationServerKey: the uncompressed P-256 point
// (65 bytes) as base64url without padding.
func (k *Key) Public() string {
	pub, err := k.priv.PublicKey.ECDH()
	if err != nil {
		return ""
	}
	return base64.RawURLEncoding.EncodeToString(pub.Bytes())
}

// vapidHeader builds "vapid t=<jwt>, k=<pub>". aud is the push service origin.
func (k *Key) vapidHeader(endpoint, subject string, now time.Time) (string, error) {
	u, err := url.Parse(endpoint)
	if err != nil || u.Scheme == "" || u.Host == "" {
		return "", errors.New("bad endpoint")
	}
	aud := u.Scheme + "://" + u.Host
	enc := base64.RawURLEncoding
	header := enc.EncodeToString([]byte(`{"typ":"JWT","alg":"ES256"}`))
	claims, _ := json.Marshal(map[string]any{
		"aud": aud,
		"exp": now.Add(12 * time.Hour).Unix(),
		"sub": subject,
	})
	signingInput := header + "." + enc.EncodeToString(claims)
	sum := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, k.priv, sum[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return "vapid t=" + signingInput + "." + enc.EncodeToString(sig) + ", k=" + k.Public(), nil
}

// DecodeKey decodes a base64url key that may or may not carry padding.
func DecodeKey(s string) ([]byte, error) {
	s = strings.TrimSpace(s)
	if b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(s, "=")); err == nil {
		return b, nil
	}
	if b, err := base64.URLEncoding.DecodeString(s); err == nil {
		return b, nil
	}
	return base64.StdEncoding.DecodeString(s)
}

// Encrypt seals payload for one subscription as an aes128gcm body
// (RFC 8188 + RFC 8291): salt(16) | rs(4) | idlen(1) | as_public(65) | ciphertext.
func Encrypt(sub Subscription, payload []byte) ([]byte, error) {
	uaBytes, err := DecodeKey(sub.Keys.P256dh)
	if err != nil || len(uaBytes) != 65 {
		return nil, errors.New("bad p256dh")
	}
	authSecret, err := DecodeKey(sub.Keys.Auth)
	if err != nil || len(authSecret) == 0 {
		return nil, errors.New("bad auth secret")
	}
	curve := ecdh.P256()
	uaPublic, err := curve.NewPublicKey(uaBytes)
	if err != nil {
		return nil, fmt.Errorf("p256dh: %w", err)
	}
	eph, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	shared, err := eph.ECDH(uaPublic)
	if err != nil {
		return nil, err
	}
	asPublic := eph.PublicKey().Bytes() // 65 bytes uncompressed

	// RFC 8291 §3.3: IKM = HKDF(salt=auth_secret, IKM=ecdh_secret,
	//   info="WebPush: info" || 0x00 || ua_public || as_public, L=32)
	keyInfo := make([]byte, 0, 14+len(uaBytes)+len(asPublic))
	keyInfo = append(keyInfo, "WebPush: info\x00"...)
	keyInfo = append(keyInfo, uaBytes...)
	keyInfo = append(keyInfo, asPublic...)
	ikm := hkdf(authSecret, shared, keyInfo, 32)

	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	prk := hkdfExtract(salt, ikm)
	cek := hkdfExpand(prk, []byte("Content-Encoding: aes128gcm\x00"), 16)
	nonce := hkdfExpand(prk, []byte("Content-Encoding: nonce\x00"), 12)

	block, err := aes.NewCipher(cek)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	// Single (last) record: payload || 0x02. The 0x02 delimiter is what
	// RFC 8188 uses for the final record, so the receiver strips it.
	plaintext := make([]byte, 0, len(payload)+1)
	plaintext = append(plaintext, payload...)
	plaintext = append(plaintext, 0x02)
	ct := gcm.Seal(nil, nonce, plaintext, nil)

	body := make([]byte, 0, 16+4+1+len(asPublic)+len(ct))
	body = append(body, salt...)
	body = binary.BigEndian.AppendUint32(body, 4096)
	body = append(body, byte(len(asPublic)))
	body = append(body, asPublic...)
	body = append(body, ct...)
	return body, nil
}

// Result reports one delivery attempt.
type Result struct {
	Status int
	Body   string
}

// Send delivers one encrypted push message. subject must be a "mailto:" or
// "https:" VAPID contact.
func (k *Key) Send(ctx context.Context, client *http.Client, sub Subscription, payload []byte, ttl int, subject string) (Result, error) {
	body, err := Encrypt(sub, payload)
	if err != nil {
		return Result{}, err
	}
	auth, err := k.vapidHeader(sub.Endpoint, subject, time.Now())
	if err != nil {
		return Result{}, err
	}
	if ttl <= 0 {
		ttl = 300
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, sub.Endpoint, bytes.NewReader(body))
	if err != nil {
		return Result{}, err
	}
	req.Header.Set("Authorization", auth)
	req.Header.Set("Content-Encoding", "aes128gcm")
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("TTL", strconv.Itoa(ttl))
	req.Header.Set("Urgency", "high")
	resp, err := client.Do(req)
	if err != nil {
		return Result{}, err
	}
	defer resp.Body.Close()
	rb, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
	res := Result{Status: resp.StatusCode, Body: strings.TrimSpace(string(rb))}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return res, fmt.Errorf("push endpoint HTTP %d", resp.StatusCode)
	}
	return res, nil
}

// ---------------------------------------------------------------- HKDF-SHA256

func hkdfExtract(salt, ikm []byte) []byte {
	if len(salt) == 0 {
		salt = make([]byte, sha256.Size)
	}
	m := hmac.New(sha256.New, salt)
	m.Write(ikm)
	return m.Sum(nil)
}

func hkdfExpand(prk, info []byte, n int) []byte {
	var out, t []byte
	for i := byte(1); len(out) < n; i++ {
		m := hmac.New(sha256.New, prk)
		m.Write(t)
		m.Write(info)
		m.Write([]byte{i})
		t = m.Sum(nil)
		out = append(out, t...)
	}
	return out[:n]
}

func hkdf(salt, ikm, info []byte, n int) []byte {
	return hkdfExpand(hkdfExtract(salt, ikm), info, n)
}
