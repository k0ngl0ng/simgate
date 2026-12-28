package relay

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"time"

	"github.com/hashicorp/yamux"
)

// Client keeps the device -> relay tunel alive and serves incoming HTTP
// requests (opened as Yamux streams by the relay) against the local API.
type Client struct {
	Addr     string // relay control address, host:port
	ID       string
	Secret   string
	LocalAPI string // e.g. 127.0.0.1:8080
	// Pin is the hex SHA-256 fingerprint of the relay's control certificate.
	// When set, the tunnel is wrapped in TLS pinned to that certificate (P0-1);
	// when empty the connection is plaintext (legacy relay).
	Pin     string
	OnState func(state, errMsg string)
}

// Run reconnects forever until ctx is cancelled.
func (c *Client) Run(ctx context.Context) {
	backoff := time.Second
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}
		start := time.Now()
		err := c.once(ctx)
		if ctx.Err() != nil {
			return
		}
		if c.OnState != nil {
			if err != nil {
				c.OnState("disconnected", err.Error())
			} else {
				c.OnState("disconnected", "")
			}
		}
		if time.Since(start) > 30*time.Second {
			backoff = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		if backoff < 30*time.Second {
			backoff *= 2
			if backoff > 30*time.Second {
				backoff = 30 * time.Second
			}
		}
	}
}

func (c *Client) once(ctx context.Context) error {
	var d net.Dialer
	raw, err := d.DialContext(ctx, "tcp", c.Addr)
	if err != nil {
		return fmt.Errorf("dial relay: %w", err)
	}
	conn := net.Conn(raw)
	if c.Pin != "" {
		tlsCfg, cerr := PinTLSConfig(c.Pin)
		if cerr != nil {
			raw.Close()
			return cerr
		}
		tlsConn := tls.Client(raw, tlsCfg)
		hctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		err = tlsConn.HandshakeContext(hctx)
		cancel()
		if err != nil {
			raw.Close()
			return fmt.Errorf("relay tls handshake: %w", err)
		}
		conn = tlsConn
	}
	if _, err := fmt.Fprintf(conn, "%s %s %s\n", ProtocolVersion, c.ID, c.Secret); err != nil {
		conn.Close()
		return fmt.Errorf("handshake: %w", err)
	}
	sess, err := yamux.Client(conn, nil)
	if err != nil {
		conn.Close()
		return fmt.Errorf("yamux: %w", err)
	}
	if c.OnState != nil {
		c.OnState("connected", "")
	}
	go func() {
		select {
		case <-ctx.Done():
			_ = sess.Close()
		case <-sess.CloseChan():
		}
	}()
	for {
		st, err := sess.AcceptStream()
		if err != nil {
			return err
		}
		go c.serveStream(st)
	}
}

// serveStream pipes one Yamux stream to the local HTTP API.
func (c *Client) serveStream(st *yamux.Stream) {
	conn, err := net.DialTimeout("tcp", c.LocalAPI, 3*time.Second)
	if err != nil {
		st.Close()
		return
	}
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(conn, st) // request: stream -> local API
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(st, conn) // response: local API -> stream
		st.Close()
		done <- struct{}{}
	}()
	<-done
	conn.Close()
	st.Close()
	<-done
}
