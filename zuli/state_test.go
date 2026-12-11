package zuli

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestScheduleRecordRoundTrip(t *testing.T) {
	mon := Schedule{
		Action: ActionTurnOff,
		Hour:   22, Minute: 30, Second: 0,
		Weekdays: [7]bool{true, false, false, true, false, false, false}, // Mon, Thu
		Enabled:  true,
	}
	rec, err := mon.Record()
	if err != nil {
		t.Fatal(err)
	}
	// zcs.py Monday-first: Mon=i0 → bit 1, Thu=i3 → bit 4 → 0x12.
	if got := rec.Weekdays; got != 0x12 {
		t.Errorf("weekdays = %#08b, want 0x12", got)
	}
	back := rec.WeekdaysMonday()
	if back != mon.Weekdays {
		t.Errorf("round trip: %v != %v", back, mon.Weekdays)
	}
	// Wire marshal/unmarshal.
	raw := rec.Marshal()
	parsed, err := ParseScheduleRecord(raw)
	if err != nil {
		t.Fatal(err)
	}
	if parsed.Action != ActionOff || parsed.Hour != 22 || parsed.Minute != 30 ||
		parsed.Weekdays != 0x12 || !parsed.Enabled {
		t.Errorf("parse mismatch: %+v", parsed)
	}
	if parsed.Key() != rec.Key() {
		t.Errorf("key mismatch: %q vs %q", parsed.Key(), rec.Key())
	}
}

func TestScheduleValidate(t *testing.T) {
	base := Schedule{Action: ActionTurnOn, Hour: 1, Minute: 2, Second: 3, Enabled: true}
	if err := base.Validate(); err != nil {
		t.Errorf("valid schedule rejected: %v", err)
	}
	bad := base
	bad.Action = "maybe"
	if err := bad.Validate(); err == nil {
		t.Error("bad action accepted")
	}
	bad = base
	bad.Hour = 24
	if err := bad.Validate(); err == nil {
		t.Error("hour 24 accepted")
	}
}

func TestClockRoundTrip(t *testing.T) {
	now := time.Date(2026, 12, 9, 14, 5, 6, 0, time.Local)
	c := ClockFromTime(now)
	if c.Weekday != byte(now.Weekday())+1 {
		t.Errorf("weekday = %d, want %d", c.Weekday, now.Weekday()+1)
	}
	back, err := ParseClock(c.Marshal())
	if err != nil {
		t.Fatal(err)
	}
	if !back.Time().Equal(now) {
		t.Errorf("round trip: %v != %v", back.Time(), now)
	}
}

func TestFileStore(t *testing.T) {
	dir := t.TempDir()
	fs, err := NewFileStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	// Missing serial.
	if _, err := fs.Load("NOPE"); !errors.Is(err, ErrNotFound) {
		t.Errorf("missing serial: err = %v, want ErrNotFound", err)
	}
	// Save, load, list.
	st := DefaultState()
	if err := fs.Save("ZSP1", st); err != nil {
		t.Fatal(err)
	}
	if err := fs.Save("ZSP2", st); err != nil {
		t.Fatal(err)
	}
	got, err := fs.Load("ZSP1")
	if err != nil {
		t.Fatal(err)
	}
	if len(got.Schedules) != 1 || got.Schedules[0].Action != ActionTurnOff || got.Brightness != 100 {
		t.Errorf("loaded state = %+v", got)
	}
	if got.UpdatedAt.IsZero() {
		t.Error("UpdatedAt not set")
	}
	list, err := fs.List()
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 2 || list[0] != "ZSP1" || list[1] != "ZSP2" {
		t.Errorf("list = %v", list)
	}
	// Invalid state rejected on save.
	bad := st
	bad.Brightness = 200
	if err := fs.Save("ZSP3", bad); err == nil {
		t.Error("out-of-range brightness saved")
	}
	// Delete is idempotent.
	if err := fs.Delete("ZSP1"); err != nil {
		t.Fatal(err)
	}
	if err := fs.Delete("ZSP1"); err != nil {
		t.Errorf("delete missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "ZSP3.json")); !os.IsNotExist(err) {
		t.Error("rejected save left a file behind")
	}
}

func TestScheduleRemovePacketFraming(t *testing.T) {
	rec := ScheduleRecord{Action: ActionOff, Hour: 7, Minute: 30, Second: 0, Weekdays: 0x7f, Enabled: true}
	want := []byte{0x34, 0x00, 0x02, 0x00, 0x00, 0x07, 0x1e, 0x00, 0x7f}
	got := ScheduleRemovePacket(rec)
	if len(got) != len(want) {
		t.Fatalf("len = %d, want %d", len(got), len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("byte %d = %02x, want %02x", i, got[i], want[i])
		}
	}
}
