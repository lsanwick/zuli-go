// Package hub owns the BLE world for the zuli server: one background scanner,
// one serialized device worker, the plug registry, and the desired-state
// store. HTTP handlers never touch a *zuli.Device directly; they call hub
// methods, which serialize everything through the worker.
package hub

import (
	"context"
	"fmt"
	"sort"
	"sync"
	"time"

	"github.com/lsanwick/zuli-go/zuli"
)

const (
	// scanWindow is how long each background scan listens.
	scanWindow = 6 * time.Second
	// scanGap is the pause between scan windows.
	scanGap = 2 * time.Second
	// opTimeout bounds any single device operation.
	opTimeout = 25 * time.Second
	// maxSubscribers caps SSE listeners (slow consumers get dropped, not blocked).
	maxSubscribers = 8

	// autoRefreshEvery is how often the supervisor re-reads live state from
	// the connected plug.
	autoRefreshEvery = 60 * time.Second
	// autoIdlePoll is the supervisor's check interval when idle.
	autoIdlePoll = 3 * time.Second
	// Auto-connect retry backoff bounds.
	autoBackoffStart = 15 * time.Second
	autoBackoffMax   = 3 * time.Minute
	// A plug is an auto-connect candidate if it advertised within this window,
	// or was seen at all within candidateFresh.
	advertisedFresh = 10 * time.Minute
	candidateFresh  = 24 * time.Hour
)

// Plug is the JSON view of a registry entry.
type Plug struct {
	Key        string    `json:"key"`
	Name       string    `json:"name"`
	Serial     string    `json:"serial,omitempty"`
	Addr       string    `json:"addr"`
	LastSeen   time.Time `json:"last_seen"`
	Connected  bool      `json:"connected"`
	RSSI       int       `json:"rssi"`
	Advertised bool      `json:"advertised"`
	// Power is the last known on/off state; null until the plug has been
	// connected (or toggled) at least once.
	Power *bool `json:"power"`
}

// DeviceSchedule is the JSON view of a wire schedule record.
type DeviceSchedule struct {
	Action     byte `json:"action"`
	Hour       byte `json:"hour"`
	Minute     byte `json:"minute"`
	Second     byte `json:"second"`
	Weekdays   byte `json:"weekdays"` // Sunday-first bitmask
	Enabled    bool `json:"enabled"`
	ScheduleID byte `json:"schedule_id"`
}

func deviceScheduleDTO(r zuli.ScheduleRecord) DeviceSchedule {
	return DeviceSchedule{
		Action: r.Action, Hour: r.Hour, Minute: r.Minute, Second: r.Second,
		Weekdays: r.Weekdays, Enabled: r.Enabled, ScheduleID: r.ScheduleID,
	}
}

// Power is the JSON view of a power telemetry reading.
type Power struct {
	CurrentMA uint16 `json:"current_ma"`
	PowerMW   uint32 `json:"power_mw"`
	PFMilli   uint16 `json:"pf_milli"`
}

// SyncReport is the JSON view of a sync run.
type SyncReport struct {
	SchedulesAdded   []string `json:"schedules_added"`
	SchedulesRemoved []string `json:"schedules_removed"`
	ClockSet         bool     `json:"clock_set"`
	BrightnessSet    int      `json:"brightness_set"`
}

func syncReportDTO(r zuli.SyncReport) SyncReport {
	return SyncReport{
		SchedulesAdded: r.SchedulesAdded, SchedulesRemoved: r.SchedulesRemoved,
		ClockSet: r.ClockSet, BrightnessSet: r.BrightnessSet,
	}
}

// Snapshot is the live state of the connected plug.
type Snapshot struct {
	Connected  bool             `json:"connected"`
	Key        string           `json:"key,omitempty"`
	Name       string           `json:"name,omitempty"`
	Serial     string           `json:"serial,omitempty"`
	On         bool             `json:"on"`
	Brightness int              `json:"brightness"`
	Mode       byte             `json:"mode"`
	Version    string           `json:"version,omitempty"`
	Schedules  []DeviceSchedule `json:"schedules,omitempty"`
	// ConfigBrightness is the brightness stored in the attribute record
	// (what a plain ON uses); nil until the config has been read. Clock is
	// the device clock as read (RFC3339 local); empty until read.
	ConfigBrightness *int        `json:"config_brightness,omitempty"`
	Clock            string      `json:"clock,omitempty"`
	Power            *Power      `json:"power,omitempty"`
	LastSync         *SyncReport `json:"last_sync,omitempty"`
	LastError        string      `json:"last_error,omitempty"`
	Scanning         bool        `json:"scanning"`
	// Diverged reports whether the stored desired state differs from what
	// is on the plug (schedules, configured brightness or clock drift).
	// Unknown device configuration counts as diverged.
	Diverged bool `json:"diverged"`
}

// State is the full document pushed to clients.
type State struct {
	Plugs    []Plug      `json:"plugs"`
	Snapshot Snapshot    `json:"snapshot"`
	Auto     bool        `json:"auto"`                // auto mode on: scan/connect/sync unattended
	AutoNote string      `json:"auto_note,omitempty"` // human-readable status of the auto loop
	Sync     *SyncReport `json:"sync,omitempty"`      // set on the sync response only
	Groups   []Group     `json:"groups"`              // persistent plug groups
}

// op is one queued device operation.
type op struct {
	fn   func(ctx context.Context) error
	resp chan error
}

// Hub coordinates BLE access. Create with New and run with Run.
type Hub struct {
	reg    *zuli.Registry
	store  *zuli.FileStore
	groups *GroupStore

	ops chan *op

	mu   sync.Mutex
	dev  *zuli.Device
	st   Snapshot
	rssi map[string]int // last RSSI per addr from scans
	adv  map[string]bool

	// Auto-mode supervisor state (guarded by mu).
	autoEnabled bool
	autoNote    string
	autoBackoff time.Duration
	lastRefresh time.Time

	// clockReadAt is when the device clock was last read (guarded by mu);
	// divergence checks extrapolate the current device time from it.
	clockReadAt time.Time

	// Event fan-out.
	subsMu sync.Mutex
	subs   map[chan State]struct{}

	scanMu   sync.Mutex // held while a scan window runs; connect waits on it
	connectM sync.Mutex // held while connecting; scanner waits on it
}

// New builds a hub over the registry, desired-state store and group store.
// Auto mode starts enabled; call Run to start the worker, scanner and
// supervisor goroutines.
func New(reg *zuli.Registry, store *zuli.FileStore, groups *GroupStore) *Hub {
	return &Hub{
		reg:         reg,
		store:       store,
		groups:      groups,
		ops:         make(chan *op, 8),
		rssi:        map[string]int{},
		adv:         map[string]bool{},
		subs:        map[chan State]struct{}{},
		autoEnabled: true,
		autoBackoff: autoBackoffStart,
	}
}

// Run starts the worker, scanner and auto-mode supervisor; it returns when
// ctx is done.
func (h *Hub) Run(ctx context.Context) {
	go h.worker(ctx)
	go h.scanner(ctx)
	go h.supervisor(ctx)
}

// --- worker ---------------------------------------------------------------

func (h *Hub) worker(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case o := <-h.ops:
			opCtx, cancel := context.WithTimeout(ctx, opTimeout)
			var err error
			if o.fn != nil {
				err = o.fn(opCtx)
			}
			cancel()
			h.mu.Lock()
			if err != nil {
				h.st.LastError = err.Error()
			} else {
				h.st.LastError = ""
			}
			h.mu.Unlock()
			o.resp <- err
		}
	}
}

// dispatch queues an op and waits for its result (bounded by opTimeout).
func (h *Hub) dispatch(fn func(ctx context.Context) error) error {
	o := &op{fn: fn, resp: make(chan error, 1)}
	select {
	case h.ops <- o:
	case <-time.After(opTimeout):
		return fmt.Errorf("zuli-hub: worker busy")
	}
	select {
	case err := <-o.resp:
		return err
	case <-time.After(opTimeout + 2*time.Second):
		return fmt.Errorf("zuli-hub: worker timed out")
	}
}

func (h *Hub) current() *zuli.Device {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.dev
}

// snapshotInto re-reads on/off, brightness and mode from the device.
func (h *Hub) snapshotInto(ctx context.Context) error {
	dev := h.current()
	if dev == nil {
		return nil
	}
	on, b, err := dev.Read(ctx)
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	mode, err := dev.Mode(ctx)
	if err != nil {
		return fmt.Errorf("mode: %w", err)
	}
	h.mu.Lock()
	h.st.On, h.st.Brightness, h.st.Mode = on, b, mode
	key := h.st.Key
	h.mu.Unlock()
	// Remember the last known power state so the UI can show and toggle
	// every plug as if it were the current state, even while disconnected.
	if key != "" {
		h.reg.SetPower(key, on)
	}
	return nil
}

// readDeviceConfigInto re-reads the device configuration: schedules,
// configured brightness and clock. It records when the clock was read so
// divergence checks can extrapolate the current device time.
func (h *Hub) readDeviceConfigInto(ctx context.Context) error {
	dev := h.current()
	if dev == nil {
		return nil
	}
	recs, err := dev.Schedules(ctx)
	if err != nil {
		return fmt.Errorf("read schedules: %w", err)
	}
	out := make([]DeviceSchedule, 0, len(recs))
	for _, r := range recs {
		out = append(out, deviceScheduleDTO(r))
	}
	cb, cbErr := dev.ConfiguredBrightness(ctx)
	clk, clkErr := dev.Clock(ctx)
	h.mu.Lock()
	h.st.Schedules = out
	if cbErr == nil {
		v := cb
		h.st.ConfigBrightness = &v
	}
	if clkErr == nil {
		h.st.Clock = clk.Time().Format(time.RFC3339)
		h.clockReadAt = time.Now()
	}
	h.mu.Unlock()
	return nil
}

// divergeClockTolerance mirrors Syncer.ClockTolerance: clock drift within
// this window does not count as diverged.
const divergeClockTolerance = 5 * time.Second

// desiredMatchesDevice reports whether the plug's cached configuration
// matches a desired state. clockRef is the wall-clock time at which the
// device clock was read; the device clock keeps ticking, so the drift is
// clockRef minus the reading, independent of when this runs.
func desiredMatchesDevice(desired zuli.DesiredState, snap Snapshot, clockRef time.Time) bool {
	want := make(map[string]bool, len(desired.Schedules))
	for _, s := range desired.Schedules {
		rec, err := s.Record()
		if err != nil {
			return false
		}
		want[rec.Key()] = true
	}
	have := make(map[string]bool, len(snap.Schedules))
	for _, ds := range snap.Schedules {
		rec := zuli.ScheduleRecord{
			Action: ds.Action, Hour: ds.Hour, Minute: ds.Minute, Second: ds.Second,
			Weekdays: ds.Weekdays, Enabled: ds.Enabled,
		}
		have[rec.Key()] = true
	}
	if len(want) != len(have) {
		return false
	}
	for k := range want {
		if !have[k] {
			return false
		}
	}
	if snap.ConfigBrightness == nil || *snap.ConfigBrightness != desired.Brightness {
		return false
	}
	if desired.ClockSync {
		if snap.Clock == "" || clockRef.IsZero() {
			return false // clock never read: cannot claim in-sync
		}
		devClock, err := time.Parse(time.RFC3339, snap.Clock)
		if err != nil {
			return false
		}
		drift := clockRef.Sub(devClock)
		if drift < -divergeClockTolerance || drift > divergeClockTolerance {
			return false
		}
	}
	return true
}

// computeDiverged reports whether the connected plug's configuration
// differs from its stored desired state. With no stored state the default
// desired state is assumed, so a fresh plug shows as diverged until synced.
func (h *Hub) computeDiverged(st Snapshot) bool {
	if !st.Connected || st.Serial == "" {
		return false
	}
	h.mu.Lock()
	clockRef := h.clockReadAt
	h.mu.Unlock()
	desired, err := h.store.Load(st.Serial)
	if err != nil {
		desired = zuli.DefaultState()
	}
	return !desiredMatchesDevice(desired, st, clockRef)
}

// --- public API -----------------------------------------------------------

// State renders the full state document.
func (h *Hub) State() State {
	h.mu.Lock()
	st := h.st
	st.Schedules = append([]DeviceSchedule(nil), h.st.Schedules...)
	if p := h.st.Power; p != nil {
		cp := *p
		st.Power = &cp
	}
	if s := h.st.LastSync; s != nil {
		cp := *s
		st.LastSync = &cp
	}
	connectedKey := h.st.Key
	auto, autoNote := h.autoEnabled, h.autoNote
	h.mu.Unlock()

	plugs := h.reg.List()
	// Sort: most recently seen first (List sorts by name; connected plug
	// floats up visually in the UI anyway).
	sort.SliceStable(plugs, func(i, j int) bool {
		return plugs[i].LastSeen.After(plugs[j].LastSeen)
	})
	out := make([]Plug, 0, len(plugs))
	for _, p := range plugs {
		out = append(out, Plug{
			Key:        p.Key(),
			Name:       p.Name,
			Serial:     p.Serial,
			Addr:       p.Addr,
			LastSeen:   p.LastSeen,
			Connected:  connectedKey != "" && (p.Key() == connectedKey || p.Addr == connectedKey),
			RSSI:       h.rssi[p.Addr],
			Advertised: h.adv[p.Addr],
			Power:      p.Power,
		})
	}
	st.Diverged = h.computeDiverged(st)
	return State{Plugs: out, Snapshot: st, Auto: auto, AutoNote: autoNote, Groups: h.groups.List()}
}

// Connect scans for and connects the named plug. It holds scanMu for the
// whole attempt so background scan windows never overlap the connect's own
// scan (lock order is always connectMu then scanMu).
func (h *Hub) Connect(key string) error {
	h.connectM.Lock()
	defer h.connectM.Unlock()
	h.scanMu.Lock()
	defer h.scanMu.Unlock()
	return h.dispatch(func(ctx context.Context) error {
		info, ok := h.reg.Find(key)
		if !ok {
			return fmt.Errorf("plug %q not in registry", key)
		}
		// A plug accepts only one BLE central, so connecting switches away
		// from whatever link is open. The caller holds connectM, so drop
		// without re-taking it.
		h.mu.Lock()
		old := h.dev
		h.dev = nil
		h.mu.Unlock()
		if old != nil {
			_ = old.Disconnect()
		}
		dev, err := zuli.Connect(ctx, &zuli.ScanOptions{Timeout: 20 * time.Second, TargetAddr: info.Addr})
		if err != nil {
			return err
		}
		serial, serr := dev.Serial(ctx)
		if serr != nil || serial == "" {
			// Serial reads are flaky; keep the known serial from the registry
			// so the connection stays keyed consistently.
			serial = info.Serial
		}
		if info.Serial != "" && serial != info.Serial {
			// The link landed on a different plug than this entry (stale addr
			// collision); drop it instead of syncing the wrong device.
			_ = dev.Disconnect()
			return fmt.Errorf("device reported serial %q, expected %q for %q", serial, info.Serial, key)
		}
		if serr == nil && serial != "" {
			if _, aerr := h.reg.Attach(info.Addr, serial); aerr != nil {
				serial = "" // attachment is best-effort
			}
		}
		newKey := info.Addr
		if serial != "" {
			newKey = serial
		}
		h.mu.Lock()
		h.dev = dev
		h.st = Snapshot{Connected: true, Key: newKey, Name: info.Name, Serial: serial}
		h.clockReadAt = time.Time{}
		h.mu.Unlock()
		if err := h.snapshotInto(ctx); err != nil {
			return err
		}
		// Best effort: cache the device configuration so divergence can be
		// judged right away. A failure leaves it unknown (diverged).
		_ = h.readDeviceConfigInto(ctx)
		// Group membership: migrate stale addr keys and seed/sync this plug
		// from its group, if it belongs to one. Best effort.
		_ = h.groupHookOnConnect(ctx, dev, []string{key, info.Addr}, serial)
		return nil
	})
}

// Disconnect releases the current connection and turns auto mode off: a
// deliberate disconnect should not be immediately undone by the supervisor.
// Re-enable with SetAuto(true).
func (h *Hub) Disconnect() error {
	h.mu.Lock()
	h.autoEnabled = false
	h.autoNote = ""
	h.mu.Unlock()
	return h.dropConnection()
}

// dropConnection releases the current connection, if any. Unlike Disconnect
// it leaves auto mode untouched (used by the supervisor on link failure).
func (h *Hub) dropConnection() error {
	h.connectM.Lock()
	defer h.connectM.Unlock()
	return h.dispatch(func(ctx context.Context) error {
		h.mu.Lock()
		dev := h.dev
		h.dev = nil
		h.st = Snapshot{}
		h.clockReadAt = time.Time{}
		h.mu.Unlock()
		if dev == nil {
			return nil
		}
		return dev.Disconnect()
	})
}

// On turns the plug on at the given brightness (default: configured brightness).
func (h *Hub) On(brightness int) error {
	if brightness < 0 || brightness > 100 {
		return fmt.Errorf("brightness %d out of range", brightness)
	}
	return h.dispatch(func(ctx context.Context) error {
		dev := h.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		if brightness == 0 {
			cb, err := dev.ConfiguredBrightness(ctx)
			if err == nil && cb > 0 {
				brightness = cb
			} else {
				brightness = 100
			}
		}
		if err := dev.On(ctx, brightness); err != nil {
			return err
		}
		return h.snapshotInto(ctx)
	})
}

// Off turns the plug off.
func (h *Hub) Off() error {
	return h.dispatch(func(ctx context.Context) error {
		dev := h.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		if err := dev.Off(ctx); err != nil {
			return err
		}
		return h.snapshotInto(ctx)
	})
}

// PowerPlug turns one plug on or off, whatever its connection state: the
// operated plug stays connected afterwards so repeat interactions are
// instant and auto mode (when on) keeps the link live; a different plug
// currently connected is switched away first. Auto mode is left untouched.
// This is the operation the UI's per-plug switch drives, so it always
// reflects the plug's state without exposing connection plumbing.
func (h *Hub) PowerPlug(key string, on bool) error {
	if _, ok := h.reg.Find(key); !ok {
		return fmt.Errorf("zuli-hub: plug %q not in registry", key)
	}
	res := h.toggleMember(key, on, true)
	if !res.OK {
		msg := res.Error
		if msg == "" {
			msg = "power toggle failed"
		}
		return fmt.Errorf("%s", msg)
	}
	return nil
}

// Refresh re-reads live state, version and power telemetry.
func (h *Hub) Refresh() error {
	err := h.dispatch(func(ctx context.Context) error {
		dev := h.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		if err := h.snapshotInto(ctx); err != nil {
			return err
		}
		if v, err := dev.Version(ctx); err == nil {
			h.mu.Lock()
			h.st.Version = v
			h.mu.Unlock()
		}
		if p, err := dev.Power(ctx); err == nil {
			h.mu.Lock()
			h.st.Power = &Power{CurrentMA: p.CurrentMA, PowerMW: p.PowerMW, PFMilli: p.PFMilli}
			h.mu.Unlock()
		}
		return nil
	})
	if err == nil {
		h.mu.Lock()
		h.lastRefresh = time.Now()
		h.mu.Unlock()
	}
	return err
}

// DeviceSchedules re-reads and caches the configuration stored on the plug
// (schedules, configured brightness, clock) and returns its schedules.
func (h *Hub) DeviceSchedules() ([]DeviceSchedule, error) {
	err := h.dispatch(func(ctx context.Context) error {
		dev := h.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		return h.readDeviceConfigInto(ctx)
	})
	if err != nil {
		return nil, err
	}
	return h.CachedSchedules(), nil
}

// CachedSchedules returns the last schedules read from the device (may be empty).
func (h *Hub) CachedSchedules() []DeviceSchedule {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]DeviceSchedule(nil), h.st.Schedules...)
}

// SyncWithReport reconciles the plug with its stored desired state.
func (h *Hub) SyncWithReport() (SyncReport, error) {
	var report SyncReport
	err := h.dispatch(func(ctx context.Context) error {
		dev := h.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		h.mu.Lock()
		serial := h.st.Serial
		h.mu.Unlock()
		if serial == "" {
			return fmt.Errorf("no serial known; reconnect once to learn it")
		}
		desired, err := h.store.Load(serial)
		if err != nil {
			return fmt.Errorf("load desired state: %w", err)
		}
		rep, err := zuli.Sync(ctx, dev, desired)
		if err != nil {
			return err
		}
		report = syncReportDTO(rep)
		h.mu.Lock()
		h.st.LastSync = &report
		h.mu.Unlock()
		if err := h.snapshotInto(ctx); err != nil {
			return err
		}
		// Refresh the cached configuration so divergence reflects the sync.
		// A re-read failure must not fail an otherwise successful sync.
		_ = h.readDeviceConfigInto(ctx)
		return nil
	})
	return report, err
}

// FindPlug reports whether a plug exists under the given registry key.
func (h *Hub) FindPlug(key string) (zuli.PlugInfo, bool) { return h.reg.Find(key) }

// Broadcast pushes the current state to all subscribers.
func (h *Hub) Broadcast() { h.broadcast() }

// Rename sets a plug's display name.
func (h *Hub) Rename(key, name string) error {
	if name == "" || len(name) > 60 {
		return fmt.Errorf("name must be 1-60 characters")
	}
	if _, err := h.reg.Rename(key, name); err != nil {
		return err
	}
	h.mu.Lock()
	if h.st.Connected && h.st.Key == key {
		h.st.Name = name
	}
	h.mu.Unlock()
	return nil
}

// Desired loads the stored desired state for a plug's serial.
func (h *Hub) Desired(key string) (zuli.DesiredState, bool, error) {
	info, ok := h.reg.Find(key)
	if !ok {
		return zuli.DesiredState{}, false, fmt.Errorf("plug %q not in registry", key)
	}
	serial := info.Serial
	if serial == "" {
		h.mu.Lock()
		if h.st.Connected && h.st.Key == key {
			serial = h.st.Serial
		}
		h.mu.Unlock()
	}
	if serial == "" {
		return zuli.DefaultState(), false, nil // not connected/know serial yet
	}
	st, err := h.store.Load(serial)
	if err != nil {
		return zuli.DefaultState(), false, nil
	}
	return st, true, nil
}

// SetDesired validates and persists a desired state for a plug's serial.
func (h *Hub) SetDesired(key string, st zuli.DesiredState) error {
	info, ok := h.reg.Find(key)
	if !ok {
		return fmt.Errorf("plug %q not in registry", key)
	}
	if err := st.Validate(); err != nil {
		return err
	}
	serial := info.Serial
	if serial == "" {
		h.mu.Lock()
		if h.st.Connected && h.st.Key == key {
			serial = h.st.Serial
		}
		h.mu.Unlock()
	}
	if serial == "" {
		return fmt.Errorf("connect the plug once before editing its desired state")
	}
	st.UpdatedAt = time.Now()
	return h.store.Save(serial, st)
}

// --- events ---------------------------------------------------------------

// Subscribe registers an event channel; callers must drain or drop it
// promptly. The channel is closed on Unsubscribe or hub shutdown.
func (h *Hub) Subscribe() (<-chan State, func()) {
	ch := make(chan State, 4)
	h.subsMu.Lock()
	h.subs[ch] = struct{}{}
	h.subsMu.Unlock()
	return ch, func() {
		h.subsMu.Lock()
		if _, ok := h.subs[ch]; ok {
			delete(h.subs, ch)
			close(ch)
		}
		h.subsMu.Unlock()
	}
}

// broadcast pushes the current state to all subscribers, dropping slow ones.
func (h *Hub) broadcast() {
	st := h.State()
	h.subsMu.Lock()
	for ch := range h.subs {
		select {
		case ch <- st:
		default: // slow consumer; drop this update
		}
	}
	h.subsMu.Unlock()
}

// --- scanner ----------------------------------------------------------------

func (h *Hub) scanner(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		h.scanMu.Lock()
		// Connect holds scanMu for its whole attempt, so reaching this point
		// means no connect is in flight. Re-check connection anyway: the
		// plug only advertises while disconnected, so skip the window.
		h.mu.Lock()
		connected := h.dev != nil
		h.mu.Unlock()
		if connected {
			h.scanMu.Unlock()
			time.Sleep(scanWindow + scanGap)
			continue
		}

		h.mu.Lock()
		h.st.Scanning = true
		h.mu.Unlock()
		sctx, cancel := context.WithTimeout(ctx, scanWindow+3*time.Second)
		devs, err := zuli.ScanAll(sctx, &zuli.ScanOptions{Timeout: scanWindow})
		cancel()
		h.mu.Lock()
		h.st.Scanning = false
		for _, sd := range devs {
			h.rssi[sd.Addr] = sd.Advert.RSSI
			h.adv[sd.Addr] = sd.Advert.Available
		}
		h.mu.Unlock()
		h.scanMu.Unlock()

		if err == nil {
			for _, sd := range devs {
				if _, isNew, terr := h.reg.Touch(sd.Addr); terr == nil && isNew {
					// New plug discovered; broadcast will pick it up.
				}
			}
		}
		h.broadcast()

		select {
		case <-ctx.Done():
			return
		case <-time.After(scanGap):
		}
	}
}

// --- auto-mode supervisor -----------------------------------------------------

// SetAuto enables or disables auto mode. Turning it on resets the retry
// backoff and wakes the supervisor immediately.
func (h *Hub) SetAuto(enabled bool) {
	h.mu.Lock()
	h.autoEnabled = enabled
	if enabled {
		h.autoBackoff = autoBackoffStart
		h.autoNote = "auto mode on"
	} else {
		h.autoNote = ""
	}
	h.mu.Unlock()
	h.broadcast()
}

// setAutoNote records a status line for the UI (no broadcast).
func (h *Hub) setAutoNote(note string) {
	h.mu.Lock()
	h.autoNote = note
	h.mu.Unlock()
}

// pickAutoCandidate chooses a plug to auto-connect: prefer ones seen
// advertising recently, else the most recently seen plug; ignore stale
// entries. Returns the registry key and display name.
func (h *Hub) pickAutoCandidate() (string, string) {
	h.mu.Lock()
	if h.dev != nil {
		h.mu.Unlock()
		return "", ""
	}
	adv := h.adv
	h.mu.Unlock()

	now := time.Now()
	var bestKey, bestName string
	var bestScore int // 2 = advertising, 1 = seen recently
	var bestSeen time.Time
	for _, p := range h.reg.List() {
		score := 0
		switch {
		case adv[p.Addr] && now.Sub(p.LastSeen) < advertisedFresh:
			score = 2
		case now.Sub(p.LastSeen) < candidateFresh:
			score = 1
		}
		if score == 0 {
			continue
		}
		if score > bestScore || (score == bestScore && p.LastSeen.After(bestSeen)) {
			bestKey, bestName, bestScore, bestSeen = p.Key(), p.Name, score, p.LastSeen
		}
	}
	return bestKey, bestName
}

// supervisor keeps the UI live: with auto mode on it connects a known plug,
// syncs its configuration to the stored desired state, and periodically
// refreshes live telemetry until the link drops or auto mode is turned off.
func (h *Hub) supervisor(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		h.mu.Lock()
		auto, connected := h.autoEnabled, h.dev != nil
		lastRefresh := h.lastRefresh
		h.mu.Unlock()

		if auto {
			switch {
			case connected:
				if time.Since(lastRefresh) >= autoRefreshEvery {
					h.autoCycle(ctx)
				}
			case h.connectInProgress():
				// a manual connect is running; wait for it to settle
			default:
				h.autoConnectCycle(ctx)
			}
		}

		if !sleepCtx(ctx, autoIdlePoll) {
			return
		}
	}
}

// autoConnectCycle tries one auto-connect plus initial bring-up.
func (h *Hub) autoConnectCycle(ctx context.Context) {
	key, name := h.pickAutoCandidate()
	if key == "" {
		h.setAutoNote("scanning for plugs…")
		return
	}
	h.setAutoNote("auto-connecting to " + name + "…")
	h.broadcast()
	if err := h.Connect(key); err != nil {
		h.mu.Lock()
		h.autoBackoff = min(h.autoBackoff*2, autoBackoffMax)
		h.mu.Unlock()
		h.setAutoNote(fmt.Sprintf("auto-connect failed (%v); retrying in %s", err, h.backoff()))
		h.broadcast()
		return
	}
	h.mu.Lock()
	h.autoBackoff = autoBackoffStart
	h.lastRefresh = time.Now()
	h.mu.Unlock()
	if !h.autoMode() {
		return // user disconnected or toggled auto off while we were connecting
	}

	// Bring the plug up to date: live telemetry, then config sync. Connect
	// already cached the device configuration (schedules, brightness, clock).
	h.setAutoNote("reading live state…")
	h.broadcast()
	if err := h.Refresh(); err != nil {
		h.setAutoNote("read failed: " + err.Error())
	}
	h.setAutoNote("syncing configuration…")
	h.broadcast()
	// The registry entry may have been re-keyed addr→serial during connect.
	desiredKey := h.connectedKey()
	if desiredKey == "" {
		desiredKey = key
	}
	// A plug with no stored state gets the default desired state, so it is
	// brought up to date (clock, brightness, schedules) on first connect.
	if _, stored, _ := h.Desired(desiredKey); !stored {
		if err := h.SetDesired(desiredKey, zuli.DefaultState()); err != nil {
			h.setAutoNote("auto-sync failed: " + err.Error())
			h.broadcast()
			return
		}
	}
	if _, err := h.SyncWithReport(); err != nil {
		h.setAutoNote("auto-sync failed: " + err.Error())
	} else {
		h.setAutoNote("live · configuration synced")
	}
	h.broadcast()
}

// autoCycle periodically refreshes a connected plug; a failed read means the
// link is gone, so drop it and let the backoff retry.
func (h *Hub) autoCycle(ctx context.Context) {
	h.setAutoNote("refreshing…")
	h.broadcast()
	if err := h.Refresh(); err != nil {
		h.mu.Lock()
		h.autoBackoff = min(h.autoBackoff*2, autoBackoffMax)
		h.mu.Unlock()
		_ = h.dropConnection()
		h.setAutoNote(fmt.Sprintf("link lost (%v); retrying in %s", err, h.backoff()))
		h.broadcast()
		return
	}
	h.mu.Lock()
	h.autoBackoff = autoBackoffStart
	h.mu.Unlock()
	h.setAutoNote("live")
	h.broadcast()
}

// backoff reports the current retry delay for status messages.
func (h *Hub) backoff() time.Duration {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.autoBackoff
}

// connectedKey returns the registry key of the currently connected plug.
func (h *Hub) connectedKey() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.st.Key
}

// autoMode reports whether auto mode is enabled.
func (h *Hub) autoMode() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.autoEnabled
}

// connectInProgress reports whether a connect is holding the locks (best
// effort; the supervisor only uses this to avoid piling on).
func (h *Hub) connectInProgress() bool {
	if h.connectM.TryLock() {
		h.connectM.Unlock()
		return false
	}
	return true
}

// sleepCtx sleeps for d, returning false if ctx was cancelled first.
func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}
