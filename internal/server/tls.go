package server

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"time"
)

// Local TLS for LAN voice calls.
//
// Microphone capture (getUserMedia) only works in a secure context, so an
// iPhone opening http://192.168.9.1:8080 cannot send uplink audio. simgated
// therefore also listens on TLS with a certificate issued by a local CA that
// is generated on first start (/etc/simgate/tls). The CA is downloadable over
// HTTP; once installed and trusted on the iPhone the HTTPS origin is a normal
// secure context and two-way calls work without any public CA or internet.

type tlsBundle struct {
	cert  tls.Certificate
	caPEM []byte
	caDER []byte
}

func localSANIPs(extra ...string) []net.IP {
	seen := map[string]bool{}
	var out []net.IP
	add := func(ip net.IP) {
		if ip == nil {
			return
		}
		k := ip.String()
		if seen[k] {
			return
		}
		seen[k] = true
		out = append(out, ip)
	}
	add(net.ParseIP("127.0.0.1"))
	add(net.ParseIP("::1"))
	add(net.ParseIP("192.168.9.1")) // this platform's fixed LAN address
	ifaces, _ := net.Interfaces()
	for _, ifc := range ifaces {
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if ipn, ok := a.(*net.IPNet); ok {
				if v4 := ipn.IP.To4(); v4 != nil && !v4.IsLoopback() {
					add(v4)
				}
			}
		}
	}
	for _, s := range extra {
		if ip := net.ParseIP(s); ip != nil {
			add(ip)
		}
	}
	return out
}

func writePEM(path, typ string, der []byte, perm os.FileMode) error {
	b := pem.EncodeToMemory(&pem.Block{Type: typ, Bytes: der})
	return os.WriteFile(path, b, perm)
}

func randSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	return rand.Int(rand.Reader, limit)
}

func newCA() (*x509.Certificate, *ecdsa.PrivateKey, []byte, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, nil, err
	}
	serial, err := randSerial()
	if err != nil {
		return nil, nil, nil, err
	}
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: "SIMGate Local CA", Organization: []string{"SIMGate"}},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().AddDate(10, 0, 0),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLenZero:        true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, nil, nil, err
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, nil, nil, err
	}
	return cert, key, der, nil
}

func certCovers(cert *x509.Certificate, ips []net.IP) bool {
	if time.Now().After(cert.NotAfter.Add(-30 * 24 * time.Hour)) {
		return false
	}
	have := map[string]bool{}
	for _, ip := range cert.IPAddresses {
		have[ip.String()] = true
	}
	for _, ip := range ips {
		if !have[ip.String()] {
			return false
		}
	}
	for _, d := range []string{"localhost", "simgate.local"} {
		found := false
		for _, n := range cert.DNSNames {
			if n == d {
				found = true
			}
		}
		if !found {
			return false
		}
	}
	return true
}

func ensureTLS(dir string) (*tlsBundle, error) {
	if dir == "" {
		dir = "."
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	caKeyPath := filepath.Join(dir, "ca.key")
	caCertPath := filepath.Join(dir, "ca.crt")
	srvKeyPath := filepath.Join(dir, "server.key")
	srvCertPath := filepath.Join(dir, "server.crt")

	var caCert *x509.Certificate
	var caKey *ecdsa.PrivateKey

	caCrtPEM, err1 := os.ReadFile(caCertPath)
	caKeyPEM, err2 := os.ReadFile(caKeyPath)
	if err1 == nil && err2 == nil {
		if cb, _ := pem.Decode(caCrtPEM); cb != nil {
			if c, err := x509.ParseCertificate(cb.Bytes); err == nil {
				if kb, _ := pem.Decode(caKeyPEM); kb != nil {
					if k, err := x509.ParseECPrivateKey(kb.Bytes); err == nil {
						caCert, caKey = c, k
					}
				}
			}
		}
	}
	if caCert == nil || caKey == nil {
		cert, key, der, err := newCA()
		if err != nil {
			return nil, fmt.Errorf("generate CA: %w", err)
		}
		keyDER, err := x509.MarshalECPrivateKey(key)
		if err != nil {
			return nil, err
		}
		if err := writePEM(caCertPath, "CERTIFICATE", der, 0o644); err != nil {
			return nil, err
		}
		if err := writePEM(caKeyPath, "EC PRIVATE KEY", keyDER, 0o600); err != nil {
			return nil, err
		}
		caCert, caKey = cert, key
	}
	caCrtPEM = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caCert.Raw})

	ips := localSANIPs()
	needIssue := true
	if sb, err := os.ReadFile(srvCertPath); err == nil {
		if kb, err := os.ReadFile(srvKeyPath); err == nil {
			if pair, err := tls.X509KeyPair(sb, kb); err == nil && len(pair.Certificate) > 0 {
				if leaf, err := x509.ParseCertificate(pair.Certificate[0]); err == nil && certCovers(leaf, ips) {
					return &tlsBundle{cert: pair, caPEM: caCrtPEM, caDER: caCert.Raw}, nil
				}
			}
		}
	}
	if needIssue {
		leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, err
		}
		serial, err := randSerial()
		if err != nil {
			return nil, err
		}
		tmpl := &x509.Certificate{
			SerialNumber: serial,
			Subject:      pkix.Name{CommonName: "simgate", Organization: []string{"SIMGate"}},
			NotBefore:    time.Now().Add(-time.Hour),
			NotAfter:     time.Now().AddDate(2, 0, 0),
			KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
			ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			DNSNames:     []string{"localhost", "simgate.local"},
			IPAddresses:  ips,
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &leafKey.PublicKey, caKey)
		if err != nil {
			return nil, fmt.Errorf("issue server cert: %w", err)
		}
		keyDER, err := x509.MarshalECPrivateKey(leafKey)
		if err != nil {
			return nil, err
		}
		if err := writePEM(srvCertPath, "CERTIFICATE", der, 0o644); err != nil {
			return nil, err
		}
		if err := writePEM(srvKeyPath, "EC PRIVATE KEY", keyDER, 0o600); err != nil {
			return nil, err
		}
		pair, err := tls.X509KeyPair(
			pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
			pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
		)
		if err != nil {
			return nil, err
		}
		return &tlsBundle{cert: pair, caPEM: caCrtPEM, caDER: caCert.Raw}, nil
	}
	return nil, fmt.Errorf("tls setup failed")
}
