// Sync reconciles a plug's stored state (schedules, clock, configured
// brightness) with an app-side DesiredState. The plug loses schedules and
// its clock on power loss, so after reconnecting, Sync re-pushes anything
// that drifted.
package zuli

import (
	"context"
	"fmt"
	"time"
)

// SyncReport lists what a Sync run changed on the device.
type SyncReport struct {
	SchedulesAdded   []string // schedule keys added
	SchedulesRemoved []string // schedule keys removed
	ClockSet         bool
	BrightnessSet    int // -1 if unchanged, else the value written
}

func (r SyncReport) Empty() bool {
	return len(r.SchedulesAdded) == 0 && len(r.SchedulesRemoved) == 0 &&
		!r.ClockSet && r.BrightnessSet < 0
}

// Syncer applies a DesiredState to a connected Device.
type Syncer struct {
	// ClockTolerance is how far the device clock may drift before sync
	// overwrites it. Defaults to 5s.
	ClockTolerance time.Duration
}

// Sync compares device state against desired and repairs differences.
// It is idempotent: a second Sync with unchanged state is a no-op.
func (s *Syncer) Sync(ctx context.Context, dev *Device, desired DesiredState) (SyncReport, error) {
	if err := desired.Validate(); err != nil {
		return SyncReport{}, err
	}
	rep := SyncReport{BrightnessSet: -1}

	// --- schedules: compare per-record, then repair ---
	wantRecords := make([]ScheduleRecord, 0, len(desired.Schedules))
	wantKeys := make(map[string]bool)
	for _, sch := range desired.Schedules {
		rec, err := sch.Record()
		if err != nil {
			return SyncReport{}, err
		}
		wantRecords = append(wantRecords, rec)
		wantKeys[rec.Key()] = true
	}
	haveRecords, err := dev.Schedules(ctx)
	if err != nil {
		return SyncReport{}, fmt.Errorf("zuli: sync: read schedules: %w", err)
	}
	haveKeys := make(map[string]bool, len(haveRecords))
	for _, rec := range haveRecords {
		haveKeys[rec.Key()] = true
	}
	for _, rec := range haveRecords {
		if !wantKeys[rec.Key()] {
			if err := dev.RemoveSchedule(ctx, rec); err != nil {
				return rep, fmt.Errorf("zuli: sync: remove %s: %w", rec.Key(), err)
			}
			rep.SchedulesRemoved = append(rep.SchedulesRemoved, rec.Key())
		}
	}
	for _, rec := range wantRecords {
		if !haveKeys[rec.Key()] {
			if err := dev.AddSchedule(ctx, rec); err != nil {
				return rep, fmt.Errorf("zuli: sync: add %s: %w", rec.Key(), err)
			}
			rep.SchedulesAdded = append(rep.SchedulesAdded, rec.Key())
		}
	}

	// --- clock ---
	if desired.ClockSync {
		devClock, err := dev.Clock(ctx)
		if err != nil {
			return rep, fmt.Errorf("zuli: sync: read clock: %w", err)
		}
		tol := s.ClockTolerance
		if tol == 0 {
			tol = 5 * time.Second
		}
		now := time.Now()
		diff := now.Sub(devClock.Time())
		if diff < -tol || diff > tol {
			if err := dev.SetClock(ctx, ClockFromTime(now)); err != nil {
				return rep, fmt.Errorf("zuli: sync: set clock: %w", err)
			}
			rep.ClockSet = true
		}
	}

	// --- configured brightness ---
	haveBright, err := dev.ConfiguredBrightness(ctx)
	if err != nil {
		return rep, fmt.Errorf("zuli: sync: read brightness: %w", err)
	}
	if haveBright != desired.Brightness {
		if err := dev.SetConfiguredBrightness(ctx, desired.Brightness); err != nil {
			return rep, fmt.Errorf("zuli: sync: set brightness: %w", err)
		}
		rep.BrightnessSet = desired.Brightness
	}

	return rep, nil
}

// Sync is a package-level shorthand for (&Syncer{}).Sync.
func Sync(ctx context.Context, dev *Device, desired DesiredState) (SyncReport, error) {
	return (&Syncer{}).Sync(ctx, dev, desired)
}

// ConnectAndSync scans, connects, loads the state stored for the device
// serial from store, and syncs it. On success the device is connected and
// matches the desired state; the caller owns Disconnect.
//
// It fails with ErrNotFound (wrapped) when no state is stored for the
// serial — call store.Save first.
func ConnectAndSync(ctx context.Context, opts *ScanOptions, store Store) (*Device, DesiredState, error) {
	dev, err := Connect(ctx, opts)
	if err != nil {
		return nil, DesiredState{}, err
	}
	serial, err := dev.Serial(ctx)
	if err != nil {
		dev.Disconnect()
		return nil, DesiredState{}, err
	}
	desired, err := store.Load(serial)
	if err != nil {
		dev.Disconnect()
		return nil, DesiredState{}, err
	}
	rep, err := Sync(ctx, dev, desired)
	if err != nil {
		return dev, desired, err
	}
	_ = rep // caller can re-run Sync to inspect the report
	return dev, desired, nil
}
