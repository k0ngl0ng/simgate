// Package region provides offline Chinese phone-number region lookup.
//
// The prefix table is the same dataset AeroSIM ships (Google libphonenumber
// fixed-line mappings + ls0f/phone HLR mobile mappings, see SOURCE.txt and
// LICENSE.txt). It is embedded gzip-compressed and parsed lazily on first use.
package region

import (
	"bufio"
	"bytes"
	"compress/gzip"
	_ "embed"
	"strings"
	"sync"
)

//go:embed zh86.txt.gz
var zh86gz []byte

var (
	once  sync.Once
	table map[string]string
)

func load() {
	table = make(map[string]string, 262144)
	zr, err := gzip.NewReader(bytes.NewReader(zh86gz))
	if err != nil {
		return
	}
	defer zr.Close()
	sc := bufio.NewScanner(zr)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || line[0] == '#' {
			continue
		}
		i := strings.IndexByte(line, '|')
		if i <= 0 || i == len(line)-1 {
			continue
		}
		table[line[:i]] = line[i+1:]
	}
}

// Lookup returns the region label for a Chinese number ("广东省深圳市",
// "北京市", …) or "" when the number is not covered. It accepts local
// (13800138000), international (+8613800138000 / 8613800138000) and
// trunk-prefixed (010…) forms.
func Lookup(number string) string {
	var b strings.Builder
	for _, r := range number {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	d := b.String()
	if d == "" {
		return ""
	}
	if strings.HasPrefix(d, "0086") {
		d = d[4:]
	}
	once.Do(load)
	if len(table) == 0 {
		return ""
	}
	cands := []string{d}
	switch {
	case strings.HasPrefix(d, "86"):
		// already international
	case len(d) == 11 && d[0] == '1':
		cands = append(cands, "86"+d)
	case strings.HasPrefix(d, "0"):
		cands = append(cands, "86"+d[1:])
	}
	for _, c := range cands {
		if !strings.HasPrefix(c, "86") {
			continue
		}
		for n := len(c); n >= 4; n-- {
			if r, ok := table[c[:n]]; ok {
				return r
			}
		}
	}
	return ""
}
