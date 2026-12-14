package main

// Apple HomeKit bridge (opt-in with -homekit).
//
// zuliserver publishes one HAP bridge on the LAN; every plug in the registry
// becomes a bridged accessory: an Outlet, or a Lightbulb with Brightness
// when the plug was last seen in dimmable mode. Writes from the Home app go
// through the hub (the same calls the REST API uses), and hub events push
// state back to HomeKit. Pairing state (keys, paired controllers) lives in
// <state dir>/homekit, so a restart keeps the bridge paired.

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"log"
	"math/big"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/brutella/hap"
	"github.com/brutella/hap/accessory"
	"github.com/brutella/hap/characteristic"
	"github.com/mdp/qrterminal/v3"
	"rsc.io/qr"

	"github.com/lsanwick/zuli-go/internal/hub"
	"github.com/lsanwick/zuli-go/zuli"
)

const (
	// hkCategoryBridge is the HAP accessory category of a bridge.
	hkCategoryBridge = 2
	// hkRebuildDelay debounces accessory-set changes (new plug, mode change)
	// before the HAP server is restarted with the new set.
	hkRebuildDelay = 5 * time.Second
	// hkCoalesce groups the On + Brightness writes the Home app sends
	// together into one plug command.
	hkCoalesce = 150 * time.Millisecond
	// hkPoll re-reads hub state when no events arrive.
	hkPoll = 30 * time.Second
)

type homeKitConfig struct {
	stateDir string
	addr     string // HAP listen address
	pin      string // optional override of the stored setup code
	name     string // bridge name shown in the Home app
}

// hkSetup is the persisted setup code and setup ID.
type hkSetup struct {
	Pin     string `json:"pin"`
	SetupID string `json:"setup_id"`
}

type homeKit struct {
	hub   *hub.Hub
	cfg   homeKitConfig
	dir   string
	setup hkSetup

	mu    sync.Mutex
	modes map[string]byte    // last known mode per plug key (persisted)
	plugs map[string]*hkPlug // accessories of the running server
	srv   *hap.Server        // running server (nil until first start)
}

// hkPlug is one bridged accessory and its pending Home-app command.
type hkPlug struct {
	key      string
	dimmable bool
	acc      *accessory.A
	on       *characteristic.On
	bright   *characteristic.Brightness  // dimmable only
	inUse    *characteristic.OutletInUse // outlet only
	kick     chan struct{}

	mu      sync.Mutex
	wantOn  bool
	wantBri int  // 0 = configured brightness
	busy    bool // a command is pending or in flight; hub state is not applied
}

func startHomeKit(ctx context.Context, h *hub.Hub, cfg homeKitConfig) (*homeKit, error) {
	hk := &homeKit{
		hub:   h,
		cfg:   cfg,
		dir:   filepath.Join(cfg.stateDir, "homekit"),
		modes: map[string]byte{},
	}
	if err := os.MkdirAll(filepath.Join(hk.dir, "hap"), 0o700); err != nil {
		return nil, err
	}
	if err := hk.loadSetup(); err != nil {
		return nil, err
	}
	hk.loadModes()
	go hk.run(ctx)
	return hk, nil
}

// hkStatus is the GET /api/homekit document.
type hkStatus struct {
	Enabled     bool   `json:"enabled"`
	Name        string `json:"name,omitempty"`
	Paired      bool   `json:"paired"`
	SetupCode   string `json:"setup_code,omitempty"` // "123-45-678"
	SetupURI    string `json:"setup_uri,omitempty"`  // X-HM:// payload of the QR code
	Accessories int    `json:"accessories"`          // bridged plugs
}

// status reports the bridge for the web UI; a nil bridge is disabled.
func (hk *homeKit) status() hkStatus {
	if hk == nil {
		return hkStatus{}
	}
	hk.mu.Lock()
	srv, n := hk.srv, len(hk.plugs)
	hk.mu.Unlock()
	return hkStatus{
		Enabled:     true,
		Name:        hk.cfg.name,
		Paired:      srv != nil && srv.IsPaired(),
		SetupCode:   fmtPin(hk.setup.Pin),
		SetupURI:    hk.setupURI(),
		Accessories: n,
	}
}

func (hk *homeKit) setupURI() string {
	return setupURI(hk.setup.Pin, hkCategoryBridge, hk.setup.SetupID)
}

// qrSVG renders text as a QR code in SVG (4-module quiet zone).
func qrSVG(text string) ([]byte, error) {
	code, err := qr.Encode(text, qr.M)
	if err != nil {
		return nil, err
	}
	const quiet = 4
	n := code.Size + 2*quiet
	var b strings.Builder
	fmt.Fprintf(&b, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges">`, n, n)
	fmt.Fprintf(&b, `<rect width="%d" height="%d" fill="#fff"/><path fill="#000" d="`, n, n)
	for y := 0; y < code.Size; y++ {
		for x := 0; x < code.Size; x++ {
			if code.Black(x, y) {
				fmt.Fprintf(&b, "M%d %dh1v1h-1z", x+quiet, y+quiet)
			}
		}
	}
	b.WriteString(`"/></svg>`)
	return []byte(b.String()), nil
}

// --- setup code / setup URI ------------------------------------------------

func (hk *homeKit) loadSetup() error {
	path := filepath.Join(hk.dir, "setup.json")
	if raw, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(raw, &hk.setup)
	}
	changed := false
	if hk.cfg.pin != "" {
		pin := strings.ReplaceAll(hk.cfg.pin, "-", "")
		if err := validPin(pin); err != nil {
			return err
		}
		if pin != hk.setup.Pin {
			hk.setup.Pin, changed = pin, true
		}
	}
	if validPin(hk.setup.Pin) != nil {
		pin, err := randomPin()
		if err != nil {
			return err
		}
		hk.setup.Pin, changed = pin, true
	}
	if len(hk.setup.SetupID) != 4 {
		id, err := randomSetupID()
		if err != nil {
			return err
		}
		hk.setup.SetupID, changed = id, true
	}
	if !changed {
		return nil
	}
	raw, _ := json.MarshalIndent(hk.setup, "", "  ")
	return os.WriteFile(path, raw, 0o600)
}

func validPin(pin string) error {
	if len(pin) != 8 {
		return fmt.Errorf("homekit: setup code must be 8 digits, got %q", pin)
	}
	for _, r := range pin {
		if r < '0' || r > '9' {
			return fmt.Errorf("homekit: setup code must be 8 digits, got %q", pin)
		}
	}
	if hap.InvalidPins[pin] {
		return fmt.Errorf("homekit: setup code %s is too simple", pin)
	}
	return nil
}

func randomPin() (string, error) {
	for {
		n, err := rand.Int(rand.Reader, big.NewInt(100_000_000))
		if err != nil {
			return "", err
		}
		pin := fmt.Sprintf("%08d", n.Int64())
		if validPin(pin) == nil {
			return pin, nil
		}
	}
}

func randomSetupID() (string, error) {
	const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	b := make([]byte, 4)
	for i := range b {
		n, err := rand.Int(rand.Reader, big.NewInt(int64(len(alphabet))))
		if err != nil {
			return "", err
		}
		b[i] = alphabet[n.Int64()]
	}
	return string(b), nil
}

// setupURI builds the X-HM:// payload the Home app reads from a QR code:
// version 0, category, IP transport flag and the setup code, base-36
// encoded to 9 characters, followed by the 4-character setup ID.
func setupURI(pin string, category int, setupID string) string {
	code, _ := strconv.ParseUint(pin, 10, 64)
	const flagIP = 2
	var payload uint64
	payload |= uint64(category&0xff) << 31
	payload |= uint64(flagIP) << 27
	payload |= code & 0x7ffffff
	enc := strings.ToUpper(strconv.FormatUint(payload, 36))
	if len(enc) < 9 {
		enc = strings.Repeat("0", 9-len(enc)) + enc
	}
	return "X-HM://" + enc + setupID
}

func fmtPin(pin string) string { return pin[:3] + "-" + pin[3:5] + "-" + pin[5:] }

func (hk *homeKit) printSetup(paired bool) {
	uri := hk.setupURI()
	fmt.Printf("zuliserver: HomeKit bridge %q, setup code %s (%s)\n", hk.cfg.name, fmtPin(hk.setup.Pin), uri)
	if paired {
		fmt.Println("zuliserver: HomeKit bridge is already paired; to pair again, remove it from the Home app first")
		return
	}
	fmt.Println("zuliserver: in the Home app choose Add Accessory and scan this code:")
	qrterminal.GenerateHalfBlock(uri, qrterminal.M, os.Stdout)
}

// --- persisted plug modes --------------------------------------------------

func (hk *homeKit) loadModes() {
	raw, err := os.ReadFile(filepath.Join(hk.dir, "modes.json"))
	if err != nil {
		return
	}
	_ = json.Unmarshal(raw, &hk.modes)
}

func (hk *homeKit) saveModesLocked() {
	raw, _ := json.MarshalIndent(hk.modes, "", "  ")
	if err := os.WriteFile(filepath.Join(hk.dir, "modes.json"), raw, 0o600); err != nil {
		log.Printf("homekit: save modes: %v", err)
	}
}

// --- accessory set ---------------------------------------------------------

// hkAID maps a plug key to a stable accessory ID (1 is the bridge). It
// stays well below 2^53 so it survives JSON number handling on iOS.
func hkAID(key string) uint64 {
	f := fnv.New32a()
	_, _ = f.Write([]byte(key))
	return uint64(f.Sum32()) + 2
}

type hkSpec struct {
	key, name, serial string
	dimmable          bool
}

// specs lists the accessories the current registry calls for, sorted by
// key, and notes newly seen plug modes.
func (hk *homeKit) specs(st hub.State) []hkSpec {
	hk.mu.Lock()
	dirty := false
	for key, li := range st.Snapshot.Live {
		if m, ok := hk.modes[key]; !ok || m != li.Mode {
			hk.modes[key] = li.Mode
			dirty = true
		}
	}
	if dirty {
		hk.saveModesLocked()
	}
	out := make([]hkSpec, 0, len(st.Plugs))
	for _, p := range st.Plugs {
		out = append(out, hkSpec{
			key:      p.Key,
			name:     p.Name,
			serial:   p.Serial,
			dimmable: hk.modes[p.Key] == zuli.ModeDimmable,
		})
	}
	hk.mu.Unlock()
	sort.Slice(out, func(i, j int) bool { return out[i].key < out[j].key })
	return out
}

// signature identifies an accessory set; a change restarts the server.
func signature(specs []hkSpec) string {
	var b strings.Builder
	for _, s := range specs {
		fmt.Fprintf(&b, "%s|%t;", s.key, s.dimmable)
	}
	return b.String()
}

func (hk *homeKit) newPlug(ctx context.Context, s hkSpec) *hkPlug {
	name := s.name
	if name == "" {
		name = "Zuli " + s.key
	}
	info := accessory.Info{
		Name:         name,
		SerialNumber: s.serial,
		Manufacturer: "Zuli",
		Model:        "Smartplug",
	}
	if info.SerialNumber == "" {
		info.SerialNumber = s.key
	}
	p := &hkPlug{key: s.key, dimmable: s.dimmable, kick: make(chan struct{}, 1)}
	if s.dimmable {
		a := accessory.NewLightbulb(info)
		p.acc, p.on = a.A, a.Lightbulb.On
		p.bright = characteristic.NewBrightness()
		a.Lightbulb.AddC(p.bright.C)
	} else {
		a := accessory.NewOutlet(info)
		p.acc, p.on, p.inUse = a.A, a.Outlet.On, a.Outlet.OutletInUse
	}
	p.acc.Id = hkAID(s.key)

	p.on.OnSetRemoteValue(func(v bool) error {
		p.mu.Lock()
		p.wantOn, p.busy = v, true
		if v && p.bright != nil {
			p.wantBri = p.bright.Value()
		}
		p.mu.Unlock()
		p.signal()
		return nil
	})
	if p.bright != nil {
		p.bright.OnSetRemoteValue(func(v int) error {
			p.mu.Lock()
			p.wantOn, p.wantBri, p.busy = v > 0, v, true
			p.mu.Unlock()
			p.signal()
			return nil
		})
	}
	go hk.plugWorker(ctx, p)
	return p
}

func (p *hkPlug) signal() {
	select {
	case p.kick <- struct{}{}:
	default:
	}
}

// plugWorker turns Home-app writes into hub commands, one at a time per
// plug, coalescing writes that arrive together.
func (hk *homeKit) plugWorker(ctx context.Context, p *hkPlug) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-p.kick:
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(hkCoalesce):
		}
		// Drain a kick that arrived during the coalesce window.
		select {
		case <-p.kick:
		default:
		}
		p.mu.Lock()
		on, bri := p.wantOn, p.wantBri
		p.mu.Unlock()

		err := hk.apply(p, on, bri)
		if err != nil {
			log.Printf("homekit: %s: turn %s: %v", p.key, onOff(on), err)
		}
		p.mu.Lock()
		pending := len(p.kick) > 0
		if !pending {
			p.busy = false
		}
		p.mu.Unlock()
		// Push the hub's view back, which also reverts a failed write.
		hk.hub.Broadcast()
		if !pending {
			hk.update(hk.hub.State())
		}
	}
}

func (hk *homeKit) apply(p *hkPlug, on bool, bri int) error {
	if !on {
		return hk.hub.PowerPlug(p.key, false)
	}
	if p.dimmable && bri > 0 {
		if !hk.hub.IsLinked(p.key) {
			if err := hk.hub.Connect(p.key); err != nil {
				return err
			}
		}
		return hk.hub.On(p.key, bri)
	}
	return hk.hub.PowerPlug(p.key, true)
}

func onOff(on bool) string {
	if on {
		return "on"
	}
	return "off"
}

// update pushes hub state into the accessories (skipping plugs with a Home
// command in flight).
func (hk *homeKit) update(st hub.State) {
	hk.mu.Lock()
	plugs := hk.plugs
	hk.mu.Unlock()
	for _, rp := range st.Plugs {
		p := plugs[rp.Key]
		if p == nil {
			continue
		}
		p.mu.Lock()
		busy := p.busy
		p.mu.Unlock()
		if busy {
			continue
		}
		on, bri, known := false, 0, false
		if li, ok := st.Snapshot.Live[rp.Key]; ok {
			on, bri, known = li.On, li.Brightness, true
		} else if rp.Power != nil {
			on, known = *rp.Power, true
		}
		if !known {
			continue
		}
		if p.on.Value() != on {
			p.on.SetValue(on)
		}
		if p.bright != nil && on && bri > 0 && p.bright.Value() != bri {
			_ = p.bright.SetValue(bri)
		}
		if p.inUse != nil && p.inUse.Value() != on {
			p.inUse.SetValue(on)
		}
	}
}

// --- server lifecycle ------------------------------------------------------

func (hk *homeKit) run(ctx context.Context) {
	events, unsubscribe := hk.hub.Subscribe()
	defer unsubscribe()
	store := hap.NewFsStore(filepath.Join(hk.dir, "hap"))
	printed := false

	for ctx.Err() == nil {
		st := hk.hub.State()
		specs := hk.specs(st)
		sig := signature(specs)

		srvCtx, cancel := context.WithCancel(ctx)
		srv, err := hk.newServer(srvCtx, store, specs)
		if err != nil {
			cancel()
			log.Printf("homekit: %v", err)
			return
		}
		if !printed {
			hk.printSetup(srv.IsPaired())
			printed = true
		} else {
			log.Printf("homekit: accessory set changed; republishing %d plug(s)", len(specs))
		}
		hk.update(st)

		done := make(chan error, 1)
		go func() { done <- srv.ListenAndServe(srvCtx) }()

		rebuild, err, exited := hk.watch(srvCtx, events, sig, done)
		cancel()
		if !exited {
			err = <-done
		}
		if err != nil && !errors.Is(err, context.Canceled) && ctx.Err() == nil {
			log.Printf("homekit: server stopped: %v", err)
			if !rebuild {
				// Listener failure (e.g. port in use): retry after a pause.
				select {
				case <-ctx.Done():
				case <-time.After(10 * time.Second):
				}
			}
		}
	}
}

// watch applies hub events until the accessory set changes (rebuild), the
// server exits (exited, with its error) or ctx ends.
func (hk *homeKit) watch(ctx context.Context, events <-chan hub.State, sig string, done <-chan error) (rebuild bool, err error, exited bool) {
	var pendingSince time.Time
	poll := time.NewTicker(hkPoll)
	defer poll.Stop()
	handle := func(st hub.State) bool {
		if signature(hk.specs(st)) != sig {
			if pendingSince.IsZero() {
				pendingSince = time.Now()
			}
			if time.Since(pendingSince) >= hkRebuildDelay {
				return true
			}
		} else {
			pendingSince = time.Time{}
		}
		hk.update(st)
		return false
	}
	for {
		select {
		case <-ctx.Done():
			return false, nil, false
		case err := <-done:
			return false, err, true
		case st, ok := <-events:
			if !ok {
				return false, nil, false
			}
			if handle(st) {
				return true, nil, false
			}
		case <-poll.C:
			if handle(hk.hub.State()) {
				return true, nil, false
			}
		}
	}
}

func (hk *homeKit) newServer(ctx context.Context, store hap.Store, specs []hkSpec) (*hap.Server, error) {
	bridge := accessory.NewBridge(accessory.Info{
		Name:         hk.cfg.name,
		Manufacturer: "zuli-go",
		Model:        "zuliserver",
		SerialNumber: "zuliserver",
	})
	bridge.Id = 1
	plugs := map[string]*hkPlug{}
	accs := make([]*accessory.A, 0, len(specs))
	for _, s := range specs {
		p := hk.newPlug(ctx, s)
		plugs[s.key] = p
		accs = append(accs, p.acc)
	}
	srv, err := hap.NewServer(store, bridge.A, accs...)
	if err != nil {
		return nil, err
	}
	srv.Addr = hk.cfg.addr
	srv.Pin = hk.setup.Pin
	srv.SetupId = hk.setup.SetupID
	hk.mu.Lock()
	hk.plugs, hk.srv = plugs, srv
	hk.mu.Unlock()
	return srv, nil
}
