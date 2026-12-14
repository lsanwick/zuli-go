package main

import (
	"strconv"
	"strings"
	"testing"
)

func TestSetupURI(t *testing.T) {
	uri := setupURI("03145154", hkCategoryBridge, "1QJ8")
	if !strings.HasPrefix(uri, "X-HM://") || !strings.HasSuffix(uri, "1QJ8") {
		t.Fatalf("bad uri %q", uri)
	}
	enc := strings.TrimSuffix(strings.TrimPrefix(uri, "X-HM://"), "1QJ8")
	if len(enc) != 9 {
		t.Fatalf("payload %q: want 9 base-36 chars", enc)
	}
	v, err := strconv.ParseUint(enc, 36, 64)
	if err != nil {
		t.Fatal(err)
	}
	if code := v & 0x7ffffff; code != 3145154 {
		t.Errorf("setup code = %d", code)
	}
	if flags := (v >> 27) & 0xf; flags != 2 {
		t.Errorf("flags = %d, want 2 (IP)", flags)
	}
	if cat := (v >> 31) & 0xff; cat != hkCategoryBridge {
		t.Errorf("category = %d", cat)
	}
	if ver := v >> 43; ver != 0 {
		t.Errorf("version = %d", ver)
	}
}

func TestPins(t *testing.T) {
	for i := 0; i < 50; i++ {
		pin, err := randomPin()
		if err != nil || validPin(pin) != nil {
			t.Fatalf("randomPin = %q, %v", pin, err)
		}
	}
	for _, bad := range []string{"12345678", "1234", "abcdefgh", "00000000"} {
		if validPin(bad) == nil {
			t.Errorf("validPin(%q) accepted", bad)
		}
	}
	if got := fmtPin("03145154"); got != "031-45-154" {
		t.Errorf("fmtPin = %q", got)
	}
}

func TestAIDStable(t *testing.T) {
	a, b := hkAID("ABC123"), hkAID("ABC123")
	if a != b || a < 2 || a >= 1<<53 {
		t.Fatalf("hkAID = %d, %d", a, b)
	}
	if hkAID("ABC123") == hkAID("ABC124") {
		t.Fatal("distinct keys collided")
	}
}

func TestSignature(t *testing.T) {
	a := signature([]hkSpec{{key: "a"}, {key: "b", dimmable: true}})
	b := signature([]hkSpec{{key: "a", name: "renamed"}, {key: "b", dimmable: true}})
	c := signature([]hkSpec{{key: "a"}, {key: "b"}})
	if a != b {
		t.Error("rename should not change the signature")
	}
	if a == c {
		t.Error("mode change should change the signature")
	}
}

func TestQRSVG(t *testing.T) {
	svg, err := qrSVG(setupURI("03145154", hkCategoryBridge, "1QJ8"))
	if err != nil {
		t.Fatal(err)
	}
	s := string(svg)
	if !strings.HasPrefix(s, "<svg") || !strings.HasSuffix(s, "</svg>") || !strings.Contains(s, "h1v1h-1z") {
		t.Fatalf("unexpected svg: %.80s", s)
	}
}

func TestStatusDisabled(t *testing.T) {
	var hk *homeKit
	if st := hk.status(); st.Enabled || st.SetupCode != "" {
		t.Fatalf("disabled status = %+v", st)
	}
}
