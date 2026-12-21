// Package hub owns the BLE world for the zuli server: one background scanner,
// one serialized device worker, persistent per-plug links, the plug registry,
// and the desired-state store. HTTP handlers never touch a *zuli.Device
// directly; they call hub methods, which serialize device access through the
// worker. Each known plug can hold its own live BLE link simultaneously (the
// Linux HCI backend multiplexes links over one adapter).
package hub

import (
	"context"
	"errors"
	"fmt"
	"log"
	"sort"
	"strings"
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

// LiveInfo is the cached live state of one connected plug.
type LiveInfo struct {
	Key        string   `json:"key"`
	Name       string   `json:"name,omitempty"`
	Serial     string   `json:"serial,omitempty"`
	On         bool     `json:"on"`
	Brightness int      `json:"brightness"`
	Mode       byte     `json:"mode"`
	Version    string   `json:"version,omitempty"`
	Schedules  []DeviceSchedule `json:"schedules,omitempty"`
	// ConfigBrightness is the brightness stored in the attribute record
	// (what a plain ON uses); nil until the config has been read. Clock is
	// the device clock as read (RFC3339 local); empty until read.
	ConfigBrightness *int        `json:"config_brightness,omitempty"`
	Clock            string      `json:"clock,omitempty"`
	Power            *Power      `json:"power,omitempty"`
	LastSync         *SyncReport `json:"last_sync,omitempty"`
	LastError        string      `json:"last_error,omitempty"`
	// Diverged reports whether the stored desired state differs from what
	// is on the plug (schedules, configured brightness or clock drift).
	// Unknown device configuration counts as diverged.
	Diverged bool `json:"diverged"`
}

// Snapshot is the hub-level live view pushed to clients.
type Snapshot struct {
	// Connected is true while any plug holds a live BLE link.
	Connected bool `json:"connected"`
	// Live holds one entry per connected plug, keyed by registry key.
	Live map[string]LiveInfo `json:"live"`
	Scanning bool `json:"scanning"`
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
	key  string // registry key of the targeted plug ("" for hub-level ops)
	fn   func(ctx context.Context) error
	resp chan error
}

// liveState is the cached live state of one connected plug, guarded by the
// link's mutex (the worker writes; API and Snapshot readers copy).
type liveState struct {
	key              string // registry key at connect time (addr or serial)
	addr             string // platform address the link was made to
	name             string
	serial           string
	on               bool
	brightness       int
	mode             byte
	version          string
	schedules        []DeviceSchedule
	configBrightness *int
	clock            string
	clockReadAt      time.Time // when the device clock was last read
	power            *Power
	lastSync         *SyncReport
	lastError        string
	lastRefresh      time.Time // when live telemetry was last re-read
}

// link is a persistent BLE connection to one plug plus its cached state.
// key is the map key the link is stored under in Hub.links.
type link struct {
	key string
	dev *zuli.Device
	mu  sync.Mutex
	st  liveState
}

// alive reports whether the underlying BLE connection is still up.
func (l *link) alive() bool {
	select {
	case <-l.dev.Alive():
		return false
	default:
		return true
	}
}

// Hub coordinates BLE access. Create with New and run with Run.
type Hub struct {
	reg    *zuli.Registry
	store  *zuli.FileStore
	groups *GroupStore

	ops chan *op

	mu    sync.Mutex
	links map[string]*link // live links, keyed by registry key
	rssi  map[string]int   // last RSSI per addr from scans
	adv   map[string]bool
	// scanning is true while a background scan window runs (guarded by mu).
	scanning bool
	// scanErr is the last background scan error ("" after a good scan),
	// guarded by mu; logged once per distinct message.
	scanErr string

	// Auto-mode supervisor state (guarded by mu).
	autoEnabled bool
	autoNote    string
	autoBackoff time.Duration

	// Event fan-out.
	subsMu sync.Mutex
	subs   map[chan State]struct{}

	scanMu   sync.Mutex // held while a scan window runs; connect waits on it
	connectM sync.Mutex // held while connecting/dropping; scanner waits on it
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
		links:       map[string]*link{},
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
			// Attribute the outcome to the targeted plug's link, if any.
			h.mu.Lock()
			if l := h.linkLocked(o.key); l != nil {
				l.mu.Lock()
				if err != nil {
					l.st.lastError = err.Error()
				} else {
					l.st.lastError = ""
				}
				l.mu.Unlock()
			}
			h.mu.Unlock()
			o.resp <- err
		}
	}
}

// dispatch queues an op and waits for its result (bounded by opTimeout).
func (h *Hub) dispatch(fn func(ctx context.Context) error) error {
	return h.dispatchKey("", fn)
}

// dispatchKey is dispatch with the targeted plug's registry key, used to
// attribute errors to that plug's link.
func (h *Hub) dispatchKey(key string, fn func(ctx context.Context) error) error {
	o := &op{key: key, fn: fn, resp: make(chan error, 1)}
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

// linkLocked resolves a registry key (current or stale addr/serial) to the
// plug's link. Caller holds h.mu; registry lookups take only the registry's
// own mutex.
func (h *Hub) linkLocked(key string) *link {
	if key == "" {
		return nil
	}
	if l, ok := h.links[key]; ok {
		return l
	}
	if info, ok := h.reg.Find(key); ok {
		if l, ok := h.links[info.Key()]; ok {
			return l
		}
		if l, ok := h.links[info.Addr]; ok {
			return l
		}
		if info.Serial != "" {
			if l, ok := h.links[info.Serial]; ok {
				return l
			}
		}
	}
	return nil
}

// resolveLink returns the plug's live link, or nil when it has none.
func (h *Hub) resolveLink(key string) *link {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.linkLocked(key)
}

// requireLink returns the plug's link or an error when it holds none.
func (h *Hub) requireLink(key string) (*link, error) {
	l := h.resolveLink(key)
	if l == nil {
		return nil, fmt.Errorf("zuli-hub: plug %q is not connected", key)
	}
	return l, nil
}

// IsLinked reports whether the plug currently holds a live BLE link.
func (h *Hub) IsLinked(key string) bool {
	l := h.resolveLink(key)
	return l != nil && l.alive()
}

// snapshotInto re-reads on/off, brightness and mode from the device.
func (h *Hub) snapshotInto(ctx context.Context, l *link) error {
	on, b, err := l.dev.Read(ctx)
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	mode, err := l.dev.Mode(ctx)
	if err != nil {
		return fmt.Errorf("mode: %w", err)
	}
	l.mu.Lock()
	l.st.on, l.st.brightness, l.st.mode = on, b, mode
	key := l.st.key
	l.mu.Unlock()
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
func (h *Hub) readDeviceConfigInto(ctx context.Context, l *link) error {
	recs, err := l.dev.Schedules(ctx)
	if err != nil {
		return fmt.Errorf("read schedules: %w", err)
	}
	out := make([]DeviceSchedule, 0, len(recs))
	for _, r := range recs {
		out = append(out, deviceScheduleDTO(r))
	}
	cb, cbErr := l.dev.ConfiguredBrightness(ctx)
	clk, clkErr := l.dev.Clock(ctx)
	l.mu.Lock()
	l.st.schedules = out
	if cbErr == nil {
		v := cb
		l.st.configBrightness = &v
	}
	if clkErr == nil {
		l.st.clock = clk.Time().Format(time.RFC3339)
		l.st.clockReadAt = time.Now()
	}
	l.mu.Unlock()
	return nil
}

// divergeClockTolerance mirrors Syncer.ClockTolerance: clock drift within
// this window does not count as diverged.
const divergeClockTolerance = 5 * time.Second

// desiredMatchesDevice reports whether the plug's cached configuration
// matches a desired state. clockRef is the wall-clock time at which the
// device clock was read; the device clock keeps ticking, so the drift is
// clockRef minus the reading, independent of when this runs.
func desiredMatchesDevice(desired zuli.DesiredState, ls liveState, clockRef time.Time) bool {
	want := make(map[string]bool, len(desired.Schedules))
	for _, s := range desired.Schedules {
		rec, err := s.Record()
		if err != nil {
			return false
		}
		want[rec.Key()] = true
	}
	have := make(map[string]bool, len(ls.schedules))
	for _, ds := range ls.schedules {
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
	if ls.configBrightness == nil || *ls.configBrightness != desired.Brightness {
		return false
	}
	if desired.ClockSync {
		if ls.clock == "" || clockRef.IsZero() {
			return false // clock never read: cannot claim in-sync
		}
		devClock, err := time.Parse(time.RFC3339, ls.clock)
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

// computeDiverged reports whether a linked plug's configuration differs
// from its stored desired state. With no stored state the default desired
// state is assumed, so a fresh plug shows as diverged until synced.
func (h *Hub) computeDiverged(l *link) bool {
	l.mu.Lock()
	ls := l.st
	l.mu.Unlock()
	if ls.serial == "" {
		return false
	}
	desired, err := h.store.Load(ls.serial)
	if err != nil {
		desired = zuli.DefaultState()
	}
	return !desiredMatchesDevice(desired, ls, ls.clockReadAt)
}

// --- public API -----------------------------------------------------------

// State renders the full state document.
func (h *Hub) State() State {
	h.mu.Lock()
	scanning := h.scanning
	auto, autoNote := h.autoEnabled, h.autoNote
	liveLinks := make([]*link, 0, len(h.links))
	for _, l := range h.links {
		if l.alive() {
			liveLinks = append(liveLinks, l)
		}
	}
	h.mu.Unlock()

	// Canonical registry key per platform address; the live map is keyed by
	// it so clients can match live entries to registry plugs.
	byAddr := map[string]string{}
	for _, p := range h.reg.List() {
		byAddr[p.Addr] = p.Key()
	}

	live := map[string]LiveInfo{}
	for _, l := range liveLinks {
		l.mu.Lock()
		ls := l.st
		l.mu.Unlock()
		canonical := l.key
		if k, ok := byAddr[ls.addr]; ok {
			canonical = k
		}
		li := LiveInfo{
			Key:              canonical,
			Name:             ls.name,
			Serial:           ls.serial,
			On:               ls.on,
			Brightness:       ls.brightness,
			Mode:             ls.mode,
			Version:          ls.version,
			Schedules:        append([]DeviceSchedule(nil), ls.schedules...),
			Clock:            ls.clock,
			LastError:        ls.lastError,
			Diverged:         h.computeDiverged(l),
		}
		if ls.configBrightness != nil {
			v := *ls.configBrightness
			li.ConfigBrightness = &v
		}
		if ls.power != nil {
			cp := *ls.power
			li.Power = &cp
		}
		if ls.lastSync != nil {
			cp := *ls.lastSync
			li.LastSync = &cp
		}
		live[canonical] = li
	}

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
			Connected:  live[p.Key()].Key != "" || live[p.Addr].Key != "",
			RSSI:       h.rssi[p.Addr],
			Advertised: h.adv[p.Addr],
			Power:      p.Power,
		})
	}
	return State{
		Plugs:    out,
		Snapshot: Snapshot{Connected: len(live) > 0, Live: live, Scanning: scanning},
		Auto:     auto,
		AutoNote: autoNote,
		Groups:   h.groups.List(),
	}
}

// Connect scans for and connects the named plug, keeping any other plug's
// live link. It holds scanMu for the whole attempt so background scan
// windows never overlap the connect's own scan (lock order is always
// connectM then scanMu).
func (h *Hub) Connect(key string) error {
	h.connectM.Lock()
	defer h.connectM.Unlock()
	h.scanMu.Lock()
	defer h.scanMu.Unlock()
	return h.dispatchKey(key, func(ctx context.Context) error {
		info, ok := h.reg.Find(key)
		if !ok {
			return fmt.Errorf("plug %q not in registry", key)
		}
		// A plug accepts only one BLE central: drop any stale link to this
		// same plug before dialling. Other plugs' links stay up. The caller
		// holds connectM, so drop without re-taking it.
		if old := h.resolveLink(key); old != nil {
			h.mu.Lock()
			delete(h.links, old.key)
			h.mu.Unlock()
			_ = old.dev.Disconnect()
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
		l := &link{
			key: newKey,
			dev: dev,
			st: liveState{
				key:    newKey,
				addr:   info.Addr,
				name:   info.Name,
				serial: serial,
			},
		}
		h.mu.Lock()
		if v, ok := h.links[newKey]; ok && v != l {
			delete(h.links, newKey)
			_ = v.dev.Disconnect()
		}
		h.links[newKey] = l
		h.mu.Unlock()
		if err := h.snapshotInto(ctx, l); err != nil {
			return err
		}
		// Best effort: cache the device configuration so divergence can be
		// judged right away. A failure leaves it unknown (diverged).
		_ = h.readDeviceConfigInto(ctx, l)
		// Group membership: migrate stale addr keys and seed/sync this plug
		// from its group, if it belongs to one. Best effort.
		_ = h.groupHookOnConnect(ctx, l, []string{key, info.Addr}, serial)
		return nil
	})
}

// Disconnect releases one plug's connection and turns auto mode off: a
// deliberate disconnect should not be immediately undone by the supervisor.
// Re-enable with SetAuto(true).
func (h *Hub) Disconnect(key string) error {
	h.mu.Lock()
	h.autoEnabled = false
	h.autoNote = ""
	h.mu.Unlock()
	return h.dropLink(key)
}

// dropLink releases one plug's connection, if any. Unlike Disconnect it
// leaves auto mode untouched (used by the supervisor on link failure).
func (h *Hub) dropLink(key string) error {
	h.connectM.Lock()
	defer h.connectM.Unlock()
	return h.dispatchKey(key, func(ctx context.Context) error {
		l := h.resolveLink(key)
		if l == nil {
			return nil
		}
		h.mu.Lock()
		delete(h.links, l.key)
		h.mu.Unlock()
		return l.dev.Disconnect()
	})
}

// DisconnectAll releases every live link.
func (h *Hub) DisconnectAll() error {
	h.connectM.Lock()
	defer h.connectM.Unlock()
	h.mu.Lock()
	all := make([]*link, 0, len(h.links))
	for k, l := range h.links {
		all = append(all, l)
		delete(h.links, k)
	}
	h.mu.Unlock()
	var firstErr error
	for _, l := range all {
		if err := l.dev.Disconnect(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// On turns one plug on at the given brightness (default: configured
// brightness). The plug must hold a live link.
func (h *Hub) On(key string, brightness int) error {
	if brightness < 0 || brightness > 100 {
		return fmt.Errorf("brightness %d out of range", brightness)
	}
	return h.dispatchKey(key, func(ctx context.Context) error {
		l, err := h.requireLink(key)
		if err != nil {
			return err
		}
		if brightness == 0 {
			cb, err := l.dev.ConfiguredBrightness(ctx)
			if err == nil && cb > 0 {
				brightness = cb
			} else {
				brightness = 100
			}
		}
		if err := l.dev.On(ctx, brightness); err != nil {
			return err
		}
		return h.snapshotInto(ctx, l)
	})
}

// Off turns one plug off. The plug must hold a live link.
func (h *Hub) Off(key string) error {
	return h.dispatchKey(key, func(ctx context.Context) error {
		l, err := h.requireLink(key)
		if err != nil {
			return err
		}
		if err := l.dev.Off(ctx); err != nil {
			return err
		}
		return h.snapshotInto(ctx, l)
	})
}

// PowerPlug turns one plug on or off, whatever its connection state: if the
// plug holds no live link it connects one first and keeps it afterwards, so
// repeat interactions are instant and auto mode (when on) keeps the link
// live. Auto mode is left untouched. This is the operation the UI's
// per-plug switch drives, so it always reflects the plug's state without
// exposing connection plumbing.
func (h *Hub) PowerPlug(key string, on bool) error {
	if _, ok := h.reg.Find(key); !ok {
		return fmt.Errorf("zuli-hub: plug %q not in registry", key)
	}
	res := h.toggleMember(key, on)
	if !res.OK {
		msg := res.Error
		if msg == "" {
			msg = "power toggle failed"
		}
		return fmt.Errorf("%s", msg)
	}
	return nil
}

// Refresh re-reads live state, version and power telemetry for one plug.
func (h *Hub) Refresh(key string) error {
	l, err := h.requireLink(key)
	if err != nil {
		return err
	}
	err = h.dispatchKey(key, func(ctx context.Context) error {
		if err := h.snapshotInto(ctx, l); err != nil {
			return err
		}
		if v, err := l.dev.Version(ctx); err == nil {
			l.mu.Lock()
			l.st.version = v
			l.mu.Unlock()
		}
		if p, err := l.dev.Power(ctx); err == nil {
			l.mu.Lock()
			l.st.power = &Power{CurrentMA: p.CurrentMA, PowerMW: p.PowerMW, PFMilli: p.PFMilli}
			l.mu.Unlock()
		}
		return nil
	})
	if err == nil {
		l.mu.Lock()
		l.st.lastRefresh = time.Now()
		l.mu.Unlock()
	}
	return err
}

// DeviceSchedules re-reads and caches the configuration stored on one plug
// (schedules, configured brightness, clock) and returns its schedules.
func (h *Hub) DeviceSchedules(key string) ([]DeviceSchedule, error) {
	l, err := h.requireLink(key)
	if err != nil {
		return nil, err
	}
	if err := h.dispatchKey(key, func(ctx context.Context) error {
		return h.readDeviceConfigInto(ctx, l)
	}); err != nil {
		return nil, err
	}
	return h.CachedSchedules(key), nil
}

// CachedSchedules returns the last schedules read from a plug (may be empty).
func (h *Hub) CachedSchedules(key string) []DeviceSchedule {
	l := h.resolveLink(key)
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]DeviceSchedule(nil), l.st.schedules...)
}

// SyncWithReport reconciles one plug with its stored desired state.
func (h *Hub) SyncWithReport(key string) (SyncReport, error) {
	var report SyncReport
	l, err := h.requireLink(key)
	if err != nil {
		return report, err
	}
	err = h.dispatchKey(key, func(ctx context.Context) error {
		l.mu.Lock()
		serial := l.st.serial
		l.mu.Unlock()
		if serial == "" {
			return fmt.Errorf("no serial known; reconnect once to learn it")
		}
		desired, err := h.store.Load(serial)
		if err != nil {
			return fmt.Errorf("load desired state: %w", err)
		}
		rep, err := zuli.Sync(ctx, l.dev, desired)
		if err != nil {
			return err
		}
		report = syncReportDTO(rep)
		l.mu.Lock()
		cp := report
		l.st.lastSync = &cp
		l.mu.Unlock()
		if err := h.snapshotInto(ctx, l); err != nil {
			return err
		}
		// Refresh the cached configuration so divergence reflects the sync.
		// A re-read failure must not fail an otherwise successful sync.
		_ = h.readDeviceConfigInto(ctx, l)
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
	if l := h.resolveLink(key); l != nil {
		l.mu.Lock()
		l.st.name = name
		l.mu.Unlock()
	}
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
		if l := h.resolveLink(key); l != nil {
			l.mu.Lock()
			serial = l.st.serial
			l.mu.Unlock()
		}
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
		if l := h.resolveLink(key); l != nil {
			l.mu.Lock()
			serial = l.st.serial
			l.mu.Unlock()
		}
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
		// means no connect is in flight. Skip the radio scan only when every
		// registry plug already holds a live link; otherwise a background
		// window may discover new plugs and refresh RSSI (the Linux HCI
		// backend multiplexes scanning with existing links).
		h.mu.Lock()
		allLinked := h.allLinkedLocked()
		h.mu.Unlock()
		if allLinked {
			h.scanMu.Unlock()
			time.Sleep(scanWindow + scanGap)
			continue
		}

		h.mu.Lock()
		h.scanning = true
		h.mu.Unlock()
		sctx, cancel := context.WithTimeout(ctx, scanWindow+3*time.Second)
		devs, err := zuli.ScanAll(sctx, &zuli.ScanOptions{Timeout: scanWindow})
		cancel()
		h.mu.Lock()
		h.scanning = false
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
		h.noteScanResult(ctx, err)
		h.broadcast()

		select {
		case <-ctx.Done():
			return
		case <-time.After(scanGap):
		}
	}
}

// noteScanResult surfaces background scan failures: it logs each distinct
// error once and shows it as the auto note, so a dead adapter (e.g. a
// binary that lost its capabilities) is visible instead of silently
// finding nothing. A good scan clears it.
func (h *Hub) noteScanResult(ctx context.Context, err error) {
	if ctx.Err() != nil {
		return
	}
	msg := ""
	if err != nil && !errors.Is(err, context.DeadlineExceeded) {
		msg = "Bluetooth unavailable: " + err.Error()
		if strings.Contains(err.Error(), "not permitted") {
			msg += " (zuliserver needs CAP_NET_RAW and CAP_NET_ADMIN)"
		}
	}
	h.mu.Lock()
	prev := h.scanErr
	h.scanErr = msg
	if msg != "" {
		h.autoNote = msg
	} else if prev != "" && h.autoNote == prev {
		h.autoNote = ""
	}
	h.mu.Unlock()
	switch {
	case msg != "" && msg != prev:
		log.Printf("zuli-hub: scan failed: %v", err)
	case msg == "" && prev != "":
		log.Printf("zuli-hub: scanning works again")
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
// entries and plugs that already hold a live link. Returns the registry key
// and display name, or "" when every plug is linked.
func (h *Hub) pickAutoCandidate() (string, string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.allLinkedLocked() {
		return "", ""
	}

	now := time.Now()
	var bestKey, bestName string
	var bestScore int // 2 = advertising, 1 = seen recently
	var bestSeen time.Time
	for _, p := range h.reg.List() {
		score := 0
		switch {
		case h.adv[p.Addr] && now.Sub(p.LastSeen) < advertisedFresh:
			score = 2
		case now.Sub(p.LastSeen) < candidateFresh:
			score = 1
		}
		if score == 0 {
			continue
		}
		// Skip plugs that already hold a live link.
		if l := h.linkLocked(p.Key()); l != nil && l.alive() {
			continue
		}
		if l := h.linkLocked(p.Addr); l != nil && l.alive() {
			continue
		}
		if score > bestScore || (score == bestScore && p.LastSeen.After(bestSeen)) {
			bestKey, bestName, bestScore, bestSeen = p.Key(), p.Name, score, p.LastSeen
		}
	}
	return bestKey, bestName
}

// allLinkedLocked reports whether every registry plug holds a live link.
// An empty registry is not "all linked" (there may be plugs to discover).
// Caller holds h.mu.
func (h *Hub) allLinkedLocked() bool {
	plugs := h.reg.List()
	if len(plugs) == 0 {
		return false
	}
	for _, p := range plugs {
		l := h.linkLocked(p.Key())
		if l == nil || !l.alive() {
			return false
		}
	}
	return true
}

// sweepDeadLinks removes links whose BLE connection dropped, so callers and
// the UI see a consistent picture even with auto mode off.
func (h *Hub) sweepDeadLinks() {
	h.mu.Lock()
	for k, l := range h.links {
		if !l.alive() {
			delete(h.links, k)
		}
	}
	h.mu.Unlock()
}

// supervisor keeps the UI live: with auto mode on it connects known plugs,
// syncs their configuration to the stored desired state, and periodically
// refreshes live telemetry. Dead links are swept regardless of auto mode.
func (h *Hub) supervisor(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		h.sweepDeadLinks()
		h.mu.Lock()
		auto := h.autoEnabled
		nLinks := len(h.links)
		h.mu.Unlock()

		if auto {
			switch {
			case h.connectInProgress():
				// a manual connect is running; wait for it to settle
			default:
				// Bring up any unlinked plugs first, then keep existing
				// links' telemetry fresh.
				if _, name := h.pickAutoCandidate(); name != "" {
					h.autoConnectCycle(ctx)
				} else if nLinks > 0 {
					h.autoCycle(ctx)
				}
			}
		}

		if !sleepCtx(ctx, autoIdlePoll) {
			return
		}
	}
}

// autoConnectCycle brings up one unlinked plug: auto-connect, initial
// bring-up and config sync. Plugs that already hold a live link are skipped
// by pickAutoCandidate; when all are linked the note reflects that.
func (h *Hub) autoConnectCycle(ctx context.Context) {
	key, name := h.pickAutoCandidate()
	if key == "" {
		h.mu.Lock()
		allLinked := h.allLinkedLocked()
		n := len(h.reg.List())
		h.mu.Unlock()
		if allLinked {
			h.setAutoNote(fmt.Sprintf("all %d plugs linked", n))
		} else {
			h.setAutoNote("scanning for plugs…")
		}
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
	h.mu.Unlock()
	if !h.autoMode() {
		return // user disconnected or toggled auto off while we were connecting
	}

	// Bring the plug up to date: live telemetry, then config sync. Connect
	// already cached the device configuration (schedules, brightness, clock).
	h.setAutoNote("reading live state…")
	h.broadcast()
	if err := h.Refresh(key); err != nil {
		h.setAutoNote("read failed: " + err.Error())
	}
	h.setAutoNote("syncing configuration…")
	h.broadcast()
	// The registry entry may have been re-keyed addr→serial during connect.
	desiredKey := h.linkKeyFor(key)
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
	if _, err := h.SyncWithReport(desiredKey); err != nil {
		h.setAutoNote("auto-sync failed: " + err.Error())
	} else {
		h.setAutoNote("live · configuration synced")
	}
	h.broadcast()
}

// autoCycle refreshes the first live link that is due (not refreshed for
// autoRefreshEvery); a failed read means that link is gone, so drop it and
// let the backoff retry. Other links are left alone.
func (h *Hub) autoCycle(ctx context.Context) {
	h.mu.Lock()
	var dueKey string
	for k, l := range h.links {
		l.mu.Lock()
		due := time.Since(l.st.lastRefresh) >= autoRefreshEvery
		l.mu.Unlock()
		if due {
			dueKey = k
			break
		}
	}
	h.mu.Unlock()
	if dueKey == "" {
		return // all links refreshed recently
	}
	h.setAutoNote("refreshing…")
	h.broadcast()
	l := h.resolveLink(dueKey)
	if l == nil {
		return
	}
	l.mu.Lock()
	name := l.st.name
	l.mu.Unlock()
	if name == "" {
		name = dueKey
	}
	if err := h.Refresh(dueKey); err != nil {
		h.mu.Lock()
		h.autoBackoff = min(h.autoBackoff*2, autoBackoffMax)
		h.mu.Unlock()
		_ = h.dropLink(dueKey)
		h.setAutoNote(fmt.Sprintf("%s link lost (%v); retrying in %s", name, err, h.backoff()))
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

// linkKeyFor returns the registry key a plug's link is currently stored
// under (it may have been re-keyed addr → serial during connect), or "".
func (h *Hub) linkKeyFor(key string) string {
	l := h.resolveLink(key)
	if l == nil {
		return ""
	}
	return l.key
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
