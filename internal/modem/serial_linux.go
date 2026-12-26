//go:build linux

package modem

import (
	"io"
	"os"

	"golang.org/x/sys/unix"
)

// openSerial configures a tty for raw 8N1 at the given baud rate.
func openSerial(path string, baud int) (io.ReadWriteCloser, error) {
	fd, err := unix.Open(path, unix.O_RDWR|unix.O_NOCTTY|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	t, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		unix.Close(fd)
		return nil, err
	}
	t.Iflag = unix.IGNPAR
	t.Oflag = 0
	t.Lflag = 0
	t.Cflag = unix.CS8 | unix.CREAD | unix.CLOCAL

	var speed uint32
	switch baud {
	case 9600:
		speed = unix.B9600
	case 19200:
		speed = unix.B19200
	case 38400:
		speed = unix.B38400
	case 57600:
		speed = unix.B57600
	case 230400:
		speed = unix.B230400
	case 460800:
		speed = unix.B460800
	case 921600:
		speed = unix.B921600
	default:
		speed = unix.B115200
	}
	t.Cflag |= speed
	t.Ispeed = speed
	t.Ospeed = speed
	t.Cc[unix.VMIN] = 1
	t.Cc[unix.VTIME] = 0

	if err := unix.IoctlSetTermios(fd, unix.TCSETS, t); err != nil {
		unix.Close(fd)
		return nil, err
	}
	return os.NewFile(uintptr(fd), path), nil
}
