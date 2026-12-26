//go:build !linux

package modem

import (
	"errors"
	"io"
)

func openSerial(path string, baud int) (io.ReadWriteCloser, error) {
	return nil, errors.New("at backend needs a Linux serial tty; use -modem mock on this OS")
}
