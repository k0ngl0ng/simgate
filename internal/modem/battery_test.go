package modem

import (
	"os"
	"path/filepath"
	"testing"
)

func writeSys(t *testing.T, root, name, file, value string) {
	t.Helper()
	dir := filepath.Join(root, name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, file), []byte(value+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestReadBattery(t *testing.T) {
	t.Run("discharging", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "battery", "type", "Battery")
		writeSys(t, root, "battery", "present", "1")
		writeSys(t, root, "battery", "capacity", "67")
		writeSys(t, root, "battery", "status", "Discharging")
		writeSys(t, root, "usb", "type", "USB")
		writeSys(t, root, "usb", "online", "0")
		got := readBatteryFrom(root)
		if !got.Present || got.Percent != 67 || got.Charging || got.Plugged || got.Status != "Discharging" {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("charging via usb", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "battery", "type", "Battery")
		writeSys(t, root, "battery", "capacity", "82")
		writeSys(t, root, "battery", "status", "Charging")
		writeSys(t, root, "usb", "type", "USB")
		writeSys(t, root, "usb", "online", "1")
		got := readBatteryFrom(root)
		if !got.Present || got.Percent != 82 || !got.Charging || !got.Plugged {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("full counts as plugged", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "sc27xx-fgu", "type", "Battery")
		writeSys(t, root, "sc27xx-fgu", "capacity", "100")
		writeSys(t, root, "sc27xx-fgu", "status", "Full")
		got := readBatteryFrom(root)
		if !got.Present || got.Percent != 100 || !got.Charging || !got.Plugged {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("stop-charge on charger still plugged", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "battery", "type", "Battery")
		writeSys(t, root, "battery", "capacity", "80")
		writeSys(t, root, "battery", "status", "Not charging")
		writeSys(t, root, "usb", "type", "USB")
		writeSys(t, root, "usb", "online", "1")
		got := readBatteryFrom(root)
		if !got.Present || got.Percent != 80 || got.Charging || !got.Plugged {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("no battery", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "ac", "type", "Mains")
		writeSys(t, root, "ac", "online", "1")
		got := readBatteryFrom(root)
		if got.Present || !got.Plugged {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("missing type file still detected by name", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "battery", "capacity", "55")
		writeSys(t, root, "battery", "status", "Discharging")
		writeSys(t, root, "usb", "online", "1")
		got := readBatteryFrom(root)
		if !got.Present || got.Percent != 55 || got.Charging || !got.Plugged {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("missing root", func(t *testing.T) {
		if got := readBatteryFrom(filepath.Join(t.TempDir(), "nope")); got.Present {
			t.Fatalf("got %+v", got)
		}
	})
	t.Run("invalid capacity skipped", func(t *testing.T) {
		root := t.TempDir()
		writeSys(t, root, "battery", "type", "Battery")
		writeSys(t, root, "battery", "capacity", "250")
		got := readBatteryFrom(root)
		if got.Present {
			t.Fatalf("got %+v", got)
		}
	})
}
