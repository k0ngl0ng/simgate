package region

import "testing"

func TestLookup(t *testing.T) {
	cases := []struct{ in, want string }{
		{"13800138000", "北京市"},
		{"+8613800138000", "北京市"},
		{"8613800138000", "北京市"},
		{"010-12345678", "北京市"}, // trunk 0 + area code → 8610
		{"10086", ""},
		{"", ""},
	}
	for _, c := range cases {
		if got := Lookup(c.in); got != c.want {
			t.Errorf("Lookup(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}
