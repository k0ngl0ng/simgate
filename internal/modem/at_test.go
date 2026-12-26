package modem

import (
	"context"
	"testing"
	"time"
)

func TestUCS2RoundTrip(t *testing.T) {
	cases := []string{"你好", "Hello 123", "+86 138-0013-8000", "验证码：482913，请勿泄露。"}
	for _, in := range cases {
		hex := encodeUCS2Hex(in)
		got, ok := decodeUCS2Hex(hex)
		if !ok || got != in {
			t.Fatalf("roundtrip %q -> %q -> %q (ok=%v)", in, hex, got, ok)
		}
	}
	if _, ok := decodeUCS2Hex("not-hex!"); ok {
		t.Fatal("decodeUCS2Hex accepted non-hex")
	}
}

func TestSplitATFields(t *testing.T) {
	got := splitATFields(`1,"REC UNREAD","+8613800138000",,"24/12/26,09:10:00+32"`)
	want := []string{"1", `"REC UNREAD"`, `"+8613800138000"`, "", `"24/12/26,09:10:00+32"`}
	if len(got) != len(want) {
		t.Fatalf("len=%d %#v", len(got), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("field %d = %q want %q", i, got[i], want[i])
		}
	}
}

func TestParseCMGL(t *testing.T) {
	out := "+CMGL: 1,\"REC UNREAD\",\"+8613800138000\",,\"24/12/26,09:10:00+32\"\r\n" +
		encodeUCS2Hex("验证码 123456") + "\r\n" +
		"+CMGL: 2,\"STO SENT\",\"10086\",,\"24/12/26,09:11:00+32\"\r\n" +
		encodeUCS2Hex("余额查询") + "\r\nOK\r\n"
	msgs := parseCMGL(out, true)
	if len(msgs) != 2 {
		t.Fatalf("got %d messages: %#v", len(msgs), msgs)
	}
	if msgs[0].Dir != "in" || msgs[0].Read || msgs[0].Text != "验证码 123456" || msgs[0].Peer != "+8613800138000" {
		t.Fatalf("msg0 = %#v", msgs[0])
	}
	if msgs[1].Dir != "out" || msgs[1].Status != "sent" || msgs[1].Text != "余额查询" {
		t.Fatalf("msg1 = %#v", msgs[1])
	}
	if !msgs[0].TS.Equal(time.Date(2024, 12, 26, 1, 10, 0, 0, time.UTC)) {
		t.Fatalf("ts = %v", msgs[0].TS)
	}
}

func TestMockDialLifecycle(t *testing.T) {
	m := NewMock()
	defer m.Close()
	events := m.Events()
	ctx := context.Background()
	c, err := m.Dial(ctx, "+8613800138000")
	if err != nil {
		t.Fatal(err)
	}
	if c.State != "dialing" {
		t.Fatalf("initial state %q", c.State)
	}
	deadline := time.After(3 * time.Second)
	for {
		select {
		case ev := <-events:
			if ev.Type == "call.update" && ev.Call != nil && ev.Call.ID == c.ID && ev.Call.State == "active" {
				goto active
			}
		case <-deadline:
			t.Fatal("mock call never became active")
		}
	}
active:
	if err := m.Hangup(ctx, c.ID); err != nil {
		t.Fatal(err)
	}
	calls, _ := m.ActiveCalls(ctx)
	if len(calls) != 0 {
		t.Fatalf("expected no active calls, got %#v", calls)
	}
	a, err := m.OpenAudio(ctx, "no-such-call")
	if err == nil || a != nil {
		t.Fatal("OpenAudio on ended call should fail")
	}
}

func TestMockSMS(t *testing.T) {
	m := NewMock()
	defer m.Close()
	s, err := m.SendSMS(context.Background(), "10086", "余额")
	if err != nil || s.Dir != "out" || s.Status != "sent" {
		t.Fatalf("send: %#v %v", s, err)
	}
	list, _ := m.ListSMS(context.Background())
	if len(list) == 0 || list[0].Text != "余额" {
		t.Fatalf("list=%#v", list)
	}
}
