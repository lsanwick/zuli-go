package zuli

import "testing"

func TestOnPacket(t *testing.T) {
	got := OnPacket(50)
	want := []byte{0x17, 0, 0, 0, 0, 50, 0, 0, 0}
	if len(got) != len(want) {
		t.Fatalf("len = %d, want %d", len(got), len(want))
	}
	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("byte %d = %02x, want %02x", i, got[i], want[i])
		}
	}
	// clamping
	if OnPacket(200)[5] != 100 || OnPacket(-5)[5] != 0 {
		t.Fatal("brightness clamping broken")
	}
}

func TestOffPacket(t *testing.T) {
	got := OffPacket()
	if len(got) != 4 || got[0] != 0x18 {
		t.Fatalf("off packet = % x", got)
	}
}

func TestParsePower(t *testing.T) {
	// Observed on-device: 2000 002b 0012e6 03af 00 xx (43 mA, 4838 mW, pf .943)
	resp := []byte{0x20, 0x00, 0x00, 0x2B, 0x00, 0x12, 0xE6, 0x03, 0xAF, 0x00, 0x11}
	p, err := ParsePower(resp)
	if err != nil {
		t.Fatal(err)
	}
	if p.CurrentMA != 43 || p.PowerMW != 4838 || p.PFMilli != 943 {
		t.Fatalf("got %+v", p)
	}
}

func TestParsePowerError(t *testing.T) {
	if _, err := ParsePower([]byte{0x20, 0x0f}); err == nil {
		t.Fatal("expected error for bad-length status")
	}
}

func TestParseMode(t *testing.T) {
	m, err := ParseMode([]byte{0x11, 0x00, 0x01})
	if err != nil || m != ModeDimmable {
		t.Fatalf("got %d %v", m, err)
	}
}

func TestStatusString(t *testing.T) {
	if StatusBadLength.Error() == "" {
		t.Fatal("bad length should error")
	}
	if StatusSuccess.Error() != "" {
		t.Fatal("success should not error")
	}
}

func TestDecodeAdvertisement(t *testing.T) {
	// Real capture: mfg data incl. LE company ID 0x0195, plug off @ 0%.
	raw := []byte{0x95, 0x01, 0x8c, 0xee, 0x00, 0x00, 0x00, 0x02}
	a := fakeAdv{localName: "Zuli Smartplug", mfg: raw, rssi: -76}
	d := DecodeAdvertisement(a)
	if !d.Available || d.Brightness != 0 {
		t.Fatalf("got %+v", d)
	}
	// on @ 100 %
	a.mfg = []byte{0x95, 0x01, 0x8c, 0xee, 0x64, 0x00, 0x00, 0x02}
	d = DecodeAdvertisement(a)
	if !d.Available || d.Brightness != 100 {
		t.Fatalf("got %+v", d)
	}
}
