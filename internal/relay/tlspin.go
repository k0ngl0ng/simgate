package relay

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// EnsureCert loads (or generates, if missing) the relay's self-signed control
// certificate in dir and returns the cert/key paths plus the SHA-256
// fingerprint of the certificate DER (hex), which devices pin via -relay-fp.
func EnsureCert(dir string) (certFile, keyFile, fingerprint string, err error) {
	if dir == "" {
		dir = "relay-tls"
	}
	certFile = filepath.Join(dir, "relay-cert.pem")
	keyFile = filepath.Join(dir, "relay-key.pem")
	if _, err := os.Stat(certFile); err == nil {
		if _, err := os.Stat(keyFile); err == nil {
			fp, err := CertFingerprintFile(certFile)
			if err != nil {
				return "", "", "", err
			}
			return certFile, keyFile, fp, nil
		}
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", "", "", err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return "", "", "", err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return "", "", "", err
	}
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: "simgate-relay", Organization: []string{"SIMGate"}},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().AddDate(10, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return "", "", "", err
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return "", "", "", err
	}
	if err := os.WriteFile(certFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644); err != nil {
		return "", "", "", err
	}
	if err := os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		return "", "", "", err
	}
	sum := sha256.Sum256(der)
	return certFile, keyFile, hex.EncodeToString(sum[:]), nil
}

// CertFingerprintFile returns the hex SHA-256 of the first certificate in a
// PEM file.
func CertFingerprintFile(certFile string) (string, error) {
	b, err := os.ReadFile(certFile)
	if err != nil {
		return "", err
	}
	block, _ := pem.Decode(b)
	if block == nil || block.Type != "CERTIFICATE" {
		return "", errors.New("relay: no certificate in " + certFile)
	}
	sum := sha256.Sum256(block.Bytes)
	return hex.EncodeToString(sum[:]), nil
}

// normalizePin lowercases and strips colons/spaces from a fingerprint string.
func normalizePin(pin string) string {
	pin = strings.ToLower(strings.TrimSpace(pin))
	pin = strings.ReplaceAll(pin, ":", "")
	pin = strings.ReplaceAll(pin, " ", "")
	return pin
}

// PinTLSConfig returns a client TLS config that accepts exactly the
// certificate whose DER SHA-256 equals pin (hex). The relay certificate is
// self-signed, so chain verification is replaced by this exact pin.
func PinTLSConfig(pin string) (*tls.Config, error) {
	want := normalizePin(pin)
	if len(want) != 64 {
		return nil, fmt.Errorf("relay: invalid fingerprint %q (want 64 hex chars = SHA-256 of cert DER)", pin)
	}
	wantBytes, err := hex.DecodeString(want)
	if err != nil {
		return nil, fmt.Errorf("relay: invalid fingerprint: %w", err)
	}
	return &tls.Config{
		MinVersion:         tls.VersionTLS12,
		InsecureSkipVerify: true, // replaced by the exact certificate pin below
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("relay: server sent no certificate")
			}
			sum := sha256.Sum256(rawCerts[0])
			if len(sum) != len(wantBytes) || subtleCompare(sum[:], wantBytes) != 1 {
				return fmt.Errorf("relay: certificate fingerprint mismatch (got %x)", sum[:8])
			}
			return nil
		},
	}, nil
}

func subtleCompare(a, b []byte) int {
	if len(a) != len(b) {
		return 0
	}
	var v byte
	for i := range a {
		v |= a[i] ^ b[i]
	}
	if v == 0 {
		return 1
	}
	return 0
}
