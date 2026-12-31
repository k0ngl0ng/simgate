package modem

import (
	"encoding/json"
	"testing"
)

func TestParseE5SIMInfo(t *testing.T) {
	t.Run("dual sim with both slots", func(t *testing.T) {
		var j e5SMSList
		raw := `{"messages":[],"dual_sim":true,"sim":{"card":1,"name":"SIM2","operator":"中国联通","state":"registered"},
			"slots":{"0":{"ok":true,"present":true,"updated":1},"1":{"ok":true,"present":true,"updated":1}}}`
		if err := json.Unmarshal([]byte(raw), &j); err != nil {
			t.Fatal(err)
		}
		info := parseE5SIMInfo(&j)
		if info.Active != 1 || !info.DualSIM || info.Operator != "中国联通" {
			t.Fatalf("info = %+v", info)
		}
		if len(info.Slots) != 2 {
			t.Fatalf("slots = %+v", info.Slots)
		}
		if info.Slots[0].Card != 0 || !info.Slots[0].Present || info.Slots[0].Active || info.Slots[0].Name != "SIM1" {
			t.Fatalf("slot0 = %+v", info.Slots[0])
		}
		if info.Slots[1].Card != 1 || !info.Slots[1].Present || !info.Slots[1].Active || info.Slots[1].Operator != "中国联通" {
			t.Fatalf("slot1 = %+v", info.Slots[1])
		}
	})
	t.Run("second slot empty", func(t *testing.T) {
		var j e5SMSList
		raw := `{"messages":[],"dual_sim":true,"sim":{"card":0,"name":"SIM1","operator":"中国移动"},
			"slots":{"0":{"ok":true,"present":true},"1":{"ok":true,"present":false}}}`
		if err := json.Unmarshal([]byte(raw), &j); err != nil {
			t.Fatal(err)
		}
		info := parseE5SIMInfo(&j)
		if info.Active != 0 || !info.DualSIM || !info.Slots[0].Present || info.Slots[1].Present {
			t.Fatalf("info = %+v", info)
		}
	})
	t.Run("legacy reply without slots", func(t *testing.T) {
		var j e5SMSList
		raw := `{"messages":[],"sim":{"card":0,"name":"SIM1","operator":"中国移动"}}`
		if err := json.Unmarshal([]byte(raw), &j); err != nil {
			t.Fatal(err)
		}
		info := parseE5SIMInfo(&j)
		if info.Active != 0 || info.DualSIM || !info.Slots[0].Present || info.Slots[0].Operator != "中国移动" {
			t.Fatalf("info = %+v", info)
		}
	})
}

func TestE5ToSMSCardFields(t *testing.T) {
	in := e5ToSMS(e5SMSRecord{Card: 1, Sim: "SIM2", Number: "10010", Text: "hi", Direction: "in"})
	if in.Card == nil || *in.Card != 1 || in.Sim != "SIM2" {
		t.Fatalf("in = %+v", in)
	}
	plain := e5ToSMS(e5SMSRecord{Number: "10010", Text: "hi", Direction: "in"})
	if plain.Card != nil || plain.Sim != "" {
		t.Fatalf("plain = %+v", plain)
	}
}
