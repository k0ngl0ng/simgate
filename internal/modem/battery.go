package modem

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Battery is the device battery snapshot read from /sys/class/power_supply.
// Present is false on mains-powered boards without a battery.
type Battery struct {
	Present  bool   `json:"present"`
	Percent  int    `json:"percent"`
	Charging bool   `json:"charging"`
	Plugged  bool   `json:"plugged"`
	Status   string `json:"status,omitempty"`
}

// powerSupplyRoot is a variable so tests can point it at a temp sysfs tree.
var powerSupplyRoot = "/sys/class/power_supply"

// ReadBattery reads the current battery state. Failures are reported as an
// absent battery rather than an error: status polls must never fail over it.
func ReadBattery() Battery {
	return readBatteryFrom(powerSupplyRoot)
}

func readTrim(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func readBatteryFrom(root string) Battery {
	entries, err := os.ReadDir(root)
	if err != nil {
		return Battery{}
	}
	var out Battery
	batteryDir := ""
	// Prefer the conventional names the E5/Unisoc fuel gauge uses, then any
	// supply whose type is Battery with a sane capacity.
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	ordered := make([]string, 0, len(names))
	for _, want := range []string{"battery", "sc27xx-fgu"} {
		for _, n := range names {
			if n == want {
				ordered = append(ordered, n)
			}
		}
	}
	for _, n := range names {
		ordered = append(ordered, n)
	}
	seen := map[string]bool{}
	for _, n := range ordered {
		if seen[n] {
			continue
		}
		seen[n] = true
		dir := filepath.Join(root, n)
		kind := readTrim(filepath.Join(dir, "type"))
		isBattery := kind == "Battery" || (kind == "" && (n == "battery" || n == "sc27xx-fgu"))
		if isBattery {
			if batteryDir == "" && readTrim(filepath.Join(dir, "present")) != "0" {
				if cap, err := strconv.Atoi(readTrim(filepath.Join(dir, "capacity"))); err == nil && cap >= 0 && cap <= 100 {
					batteryDir = dir
					out.Percent = cap
					out.Status = readTrim(filepath.Join(dir, "status"))
				}
			}
			continue
		}
		isCharger := kind == "USB" || kind == "Mains" || kind == "Wireless" ||
			(kind == "" && (n == "usb" || n == "ac"))
		if isCharger && readTrim(filepath.Join(dir, "online")) == "1" {
			out.Plugged = true
		}
	}
	if batteryDir == "" {
		return Battery{Present: false, Plugged: out.Plugged}
	}
	out.Present = true
	switch out.Status {
	case "Charging", "Full":
		out.Charging = true
		out.Plugged = true
	}
	return out
}
