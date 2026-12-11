// Desired-state storage: the app-side source of truth for schedules, clock
// policy and configured brightness. The plug forgets everything on power
// loss, so this is what gets re-synced (sync.go).
package zuli

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// ErrNotFound is returned by Store.Load when no state is stored for a serial.
var ErrNotFound = errors.New("zuli: no stored state")

// Action identifies what a scheduled command does.
type Action string

// Schedule actions (mirror ActionOn/ActionOff wire values).
const (
	ActionTurnOn  Action = "on"
	ActionTurnOff Action = "off"
)

// Schedule is a desired timer in human-friendly form. Weekdays is
// Monday-first (index 0 = Monday), matching zcs.py ordering.
type Schedule struct {
	Action   Action  `json:"action"` // "on" or "off"
	Hour     int     `json:"hour"`   // 0-23
	Minute   int     `json:"minute"` // 0-59
	Second   int     `json:"second"` // 0-59
	Weekdays [7]bool `json:"weekdays"`
	Enabled  bool    `json:"enabled"`
}

// Validate checks the schedule's field ranges.
func (s Schedule) Validate() error {
	switch s.Action {
	case ActionTurnOn, ActionTurnOff:
	default:
		return fmt.Errorf("zuli: schedule action %q (want %q or %q)", s.Action, ActionTurnOn, ActionTurnOff)
	}
	if s.Hour < 0 || s.Hour > 23 || s.Minute < 0 || s.Minute > 59 || s.Second < 0 || s.Second > 59 {
		return fmt.Errorf("zuli: schedule time %02d:%02d:%02d out of range", s.Hour, s.Minute, s.Second)
	}
	return nil
}

// Record converts to the device wire record.
func (s Schedule) Record() (ScheduleRecord, error) {
	if err := s.Validate(); err != nil {
		return ScheduleRecord{}, err
	}
	return ScheduleRecord{
		Action:   wireAction(s.Action),
		Hour:     byte(s.Hour),
		Minute:   byte(s.Minute),
		Second:   byte(s.Second),
		Weekdays: WeekdayBits(s.Weekdays),
		Enabled:  s.Enabled,
	}, nil
}

func wireAction(a Action) byte {
	if a == ActionTurnOff {
		return ActionOff
	}
	return ActionOn
}

// DesiredState is everything an app wants a plug to remember.
type DesiredState struct {
	Schedules  []Schedule `json:"schedules"`
	Brightness int        `json:"brightness"` // configured brightness for plain ON, 0-100
	ClockSync  bool       `json:"clock_sync"` // when true, sync pushes the current local time
	UpdatedAt  time.Time  `json:"updated_at"`
}

// DefaultState returns a starting point: every-day 8:00 off, default
// brightness 100, clock sync on.
func DefaultState() DesiredState {
	var wd [7]bool
	for i := range wd {
		wd[i] = true
	}
	return DesiredState{
		Schedules: []Schedule{{
			Action:   ActionTurnOff,
			Hour:     8,
			Minute:   0,
			Second:   0,
			Weekdays: wd,
			Enabled:  true,
		}},
		Brightness: 100,
		ClockSync:  true,
		UpdatedAt:  time.Now(),
	}
}

// Validate checks the whole desired state.
func (d DesiredState) Validate() error {
	if len(d.Schedules) > MaxSchedules {
		return fmt.Errorf("zuli: %d schedules exceeds device maximum %d", len(d.Schedules), MaxSchedules)
	}
	if d.Brightness < 0 || d.Brightness > 100 {
		return fmt.Errorf("zuli: brightness %d out of range", d.Brightness)
	}
	for _, s := range d.Schedules {
		if err := s.Validate(); err != nil {
			return err
		}
	}
	return nil
}

// Store persists DesiredState per device serial.
type Store interface {
	// Load returns the state stored for serial, or ErrNotFound.
	Load(serial string) (DesiredState, error)
	// Save stores the state for serial, overwriting any previous value.
	Save(serial string, state DesiredState) error
	// Delete removes the state for serial. Missing serial is not an error.
	Delete(serial string) error
}

// MaxSchedules is the device schedule capacity reported by 0x30.
const MaxSchedules = 10

// FileStore keeps one JSON file per serial in a base directory.
type FileStore struct {
	dir string
}

// NewFileStore returns a FileStore rooted at dir, creating it if needed.
// Suggested dir: filepath.Join(os.UserConfigDir(), "zuli-go").
func NewFileStore(dir string) (*FileStore, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("zuli: state dir: %w", err)
	}
	return &FileStore{dir: dir}, nil
}

func (fs *FileStore) path(serial string) string {
	// Serials are alphanumeric in practice; sanitize anyway.
	safe := filepath.Base(serial)
	return filepath.Join(fs.dir, safe+".json")
}

// Load implements Store.
func (fs *FileStore) Load(serial string) (DesiredState, error) {
	raw, err := os.ReadFile(fs.path(serial))
	if err != nil {
		if os.IsNotExist(err) {
			return DesiredState{}, ErrNotFound
		}
		return DesiredState{}, fmt.Errorf("zuli: read state: %w", err)
	}
	var st DesiredState
	if err := json.Unmarshal(raw, &st); err != nil {
		return DesiredState{}, fmt.Errorf("zuli: parse state %q: %w", serial, err)
	}
	return st, nil
}

// Save implements Store.
func (fs *FileStore) Save(serial string, state DesiredState) error {
	if err := state.Validate(); err != nil {
		return err
	}
	state.UpdatedAt = time.Now()
	raw, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(fs.path(serial), raw, 0o644)
}

// Delete implements Store.
func (fs *FileStore) Delete(serial string) error {
	err := os.Remove(fs.path(serial))
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("zuli: delete state: %w", err)
	}
	return nil
}

// List returns the serials with stored state, sorted.
func (fs *FileStore) List() ([]string, error) {
	entries, err := os.ReadDir(fs.dir)
	if err != nil {
		return nil, fmt.Errorf("zuli: list state dir: %w", err)
	}
	var out []string
	for _, e := range entries {
		if e.IsDir() || filepath.Ext(e.Name()) != ".json" {
			continue
		}
		out = append(out, e.Name()[:len(e.Name())-len(".json")])
	}
	sort.Strings(out)
	return out, nil
}
