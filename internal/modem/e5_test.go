package modem

import (
	"encoding/json"
	"testing"
	"time"
)

func TestUnescapeMM(t *testing.T) {
	// 中国联通 as emitted by `mmcli -K` (octal UTF-8 bytes).
	if got := unescapeMM(`\344\270\255\345\233\275\350\201\224\351\200\232`); got != "中国联通" {
		t.Fatalf("unescape = %q", got)
	}
	if got := unescapeMM(`a\nb\\c`); got != "a\nb\\c" {
		t.Fatalf("unescape control = %q", got)
	}
	if got := unescapeMM("plain"); got != "plain" {
		t.Fatalf("plain = %q", got)
	}
}

func TestParseKV(t *testing.T) {
	sample := `modem.generic.state                             : connected
modem.generic.signal-quality.value              : 52
modem.3gpp.operator-name                        : \344\270\255\345\233\275\350\201\224\351\200\232
modem.generic.own-numbers.value[1]              : 8613551328786
weird.key                                       : a:b:c
garbage line without colon
`
	kv := parseKV(sample)
	if kv["modem.generic.state"] != "connected" {
		t.Fatalf("state = %q", kv["modem.generic.state"])
	}
	if kv["modem.generic.signal-quality.value"] != "52" {
		t.Fatalf("sq = %q", kv["modem.generic.signal-quality.value"])
	}
	if unescapeMM(kv["modem.3gpp.operator-name"]) != "中国联通" {
		t.Fatalf("operator = %q", kv["modem.3gpp.operator-name"])
	}
	if kv["modem.generic.own-numbers.value[1]"] != "8613551328786" {
		t.Fatalf("number = %q", kv["modem.generic.own-numbers.value[1]"])
	}
	if kv["weird.key"] != "a:b:c" {
		t.Fatalf("colon value = %q", kv["weird.key"])
	}
}

func TestSignalBars(t *testing.T) {
	cases := map[int]int{0: 0, 5: 1, 25: 1, 30: 2, 50: 3, 70: 4, 90: 5, 100: 5, 52: 3}
	for pct, want := range cases {
		if got := signalBars(pct); got != want {
			t.Errorf("signalBars(%d) = %d, want %d", pct, got, want)
		}
	}
}

func TestE5ToSMS(t *testing.T) {
	raw := `{"messages":[
		{"id":1000000004,"card":0,"sim":"SIM1","number":"10010","text":"你好","time":"2026-12-06T14:32:14+08:00","state":"received","direction":"in","unread":true},
		{"id":12,"card":1,"sim":"SIM2","number":"+8613800138000","text":"hi","time":"2026-12-06T14:33:00+08:00","state":"sent","direction":"out","unread":false}
	]}`
	var j e5SMSList
	if err := json.Unmarshal([]byte(raw), &j); err != nil {
		t.Fatal(err)
	}
	if len(j.Messages) != 2 {
		t.Fatalf("messages = %d", len(j.Messages))
	}
	in := e5ToSMS(j.Messages[0])
	if in.ID != "1000000004" || in.Dir != "in" || in.Peer != "10010" || in.Text != "你好" || in.Read {
		t.Fatalf("in = %+v", in)
	}
	if in.TS.Format("2006-01-02 15:04") != "2026-12-06 14:32" {
		t.Fatalf("in ts = %v", in.TS)
	}
	out := e5ToSMS(j.Messages[1])
	if out.ID != "12" || out.Dir != "out" || out.Status != "sent" || !out.Read {
		t.Fatalf("out = %+v", out)
	}
	if out.TS.Location() == time.UTC && out.TS.Hour() == 6 {
		// RFC3339 parsing keeps the +08:00 offset, not UTC.
		t.Fatalf("offset lost: %v", out.TS)
	}
}

func TestFindCallProps(t *testing.T) {
	// mmcli -J -o output as nested under call.properties.
	raw := `{"call":{"dbus-path":"/org/freedesktop/ModemManager1/Call/3","properties":{
		"state":"ringing-in","number":"+8613800138000","direction":"incoming","sim-slot":1,"state-reason":"incoming call"}}}`
	var v any
	if err := json.Unmarshal([]byte(raw), &v); err != nil {
		t.Fatal(err)
	}
	p := findCallProps(v)
	if p == nil || p["state"] != "ringing-in" || p["number"] != "+8613800138000" {
		t.Fatalf("props = %v", p)
	}
	if got := mapMMCallState(strVal(p["state"])); got != "ringing" {
		t.Fatalf("state = %q", got)
	}
	if got := strVal(p["sim-slot"]); got != "1" {
		t.Fatalf("sim-slot = %q", got)
	}
}

func TestCallListPaths(t *testing.T) {
	for _, raw := range []string{
		`{"modem.voice.call":["/org/freedesktop/ModemManager1/Call/1","/org/freedesktop/ModemManager1/Call/2"]}`,
		`{"modem":{"voice":{"calls":["/org/freedesktop/ModemManager1/Call/1","/org/freedesktop/ModemManager1/Call/1"]}}}`,
		`{}`,
	} {
		var v any
		if err := json.Unmarshal([]byte(raw), &v); err != nil {
			t.Fatal(err)
		}
		var paths []string
		collectCallPaths(v, &paths)
		if len(paths) == 0 && raw != `{}` {
			t.Fatalf("no paths from %s", raw)
		}
	}
}

func TestCallIDValidation(t *testing.T) {
	if id, ok := e5CallID("15"); !ok || id != "15" {
		t.Fatalf("plain id: %q %v", id, ok)
	}
	if id, ok := e5CallID("/org/freedesktop/ModemManager1/Call/7"); !ok || id != "7" {
		t.Fatalf("path id: %q %v", id, ok)
	}
	for _, bad := range []string{"", "abc", "1/2", "../x"} {
		if _, ok := e5CallID(bad); ok {
			t.Errorf("accepted bad id %q", bad)
		}
	}
}

func TestVoiceCallReady(t *testing.T) {
	for _, tc := range []struct {
		dir, state string
		want       bool
	}{
		{"outgoing", "dialing", false},
		{"outgoing", "ringing-out", true},
		{"outgoing", "active", true},
		{"outgoing", "held", false},
		{"outgoing", "terminated", false},
		{"incoming", "ringing-in", false},
		{"incoming", "active", true},
		{"incoming", "held", false},
		{"", "active", false},
	} {
		if got := voiceCallReady(tc.dir, tc.state); got != tc.want {
			t.Errorf("voiceCallReady(%q, %q) = %v, want %v", tc.dir, tc.state, got, tc.want)
		}
	}
}

func TestMapVoiceObserverState(t *testing.T) {
	for raw, want := range map[string]string{
		"dialing":     "dialing",
		"ringing-out": "alerting",
		"ringing-in":  "ringing",
		"waiting":     "ringing",
		"active":      "active",
		"held":        "held",
		"terminated":  "",
		"unknown":     "",
	} {
		if got := mapVoiceObserverState(raw); got != want {
			t.Errorf("mapVoiceObserverState(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestParseVoiceState(t *testing.T) {
	raw := `{"available":true,"active":true,"observer_ready":true,"error":null,"calls":[{"id":"85","state":"ringing-out","reason":"unknown","number":"10010","direction":"outgoing","card":0,"sim":"SIM1"}]}`
	st, err := parseVoiceState([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if !st.Active || !st.ObserverReady || len(st.Calls) != 1 {
		t.Fatalf("parsed %+v", st)
	}
	c := st.Calls[0]
	if c.ID != "85" || c.State != "ringing-out" || c.Direction != "outgoing" || c.Number != "10010" {
		t.Fatalf("call %+v", c)
	}
	if _, err := parseVoiceState([]byte("not json")); err == nil {
		t.Fatal("accepted invalid json")
	}
}
