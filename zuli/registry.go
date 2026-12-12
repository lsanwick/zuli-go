// Plug registry: remembers the plugs we have seen, their friendly names and
// serial numbers. This is the app-side roster the TUI works from; desired
// states are stored separately per serial (FileStore).
package zuli

import (
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

// PlugInfo describes one known plug.
type PlugInfo struct {
	Name     string    `json:"name"`
	Serial   string    `json:"serial,omitempty"` // set once connected
	Addr     string    `json:"addr"`             // last platform address
	LastSeen time.Time `json:"last_seen"`
	// Power is the last known on/off state, recorded whenever the plug's
	// live state is read or changed. Nil until first seen connected.
	Power *bool `json:"power,omitempty"`
}

// Registry persists PlugInfo in a single JSON file. All methods are safe for
// concurrent use.
type Registry struct {
	mu    sync.Mutex
	path  string
	plugs map[string]*PlugInfo // keyed by serial when known, else by addr
}

// OpenRegistry loads the registry from filepath.Join(dir, "registry.json"),
// creating it (empty) if missing.
func OpenRegistry(dir string) (*Registry, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("zuli: registry dir: %w", err)
	}
	path := filepath.Join(dir, "registry.json")
	r := &Registry{path: path, plugs: map[string]*PlugInfo{}}
	raw, err := os.ReadFile(path)
	if err == nil {
		if err := json.Unmarshal(raw, &r.plugs); err != nil {
			return nil, fmt.Errorf("zuli: parse registry %q: %w", path, err)
		}
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("zuli: read registry: %w", err)
	}
	return r, nil
}

// List returns all known plugs, sorted by name.
func (r *Registry) List() []PlugInfo {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]PlugInfo, 0, len(r.plugs))
	for _, p := range r.plugs {
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// Touch records a scan sighting of the plug at addr. If the plug is already
// known (matched by addr, or later by serial) its LastSeen is refreshed and
// Touch reports isNew=false. Otherwise a new entry is created with a random
// name and Touch reports isNew=true.
func (r *Registry) Touch(addr string) (*PlugInfo, bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	// Match by addr first.
	for _, p := range r.plugs {
		if p.Addr == addr {
			p.LastSeen = time.Now()
			cp := *p
			return &cp, false, r.save()
		}
	}
	p := &PlugInfo{Name: RandomPlugName(), Addr: addr, LastSeen: time.Now()}
	r.plugs[addr] = p
	cp := *p
	return &cp, true, r.save()
}

// Attach links a known plug (matched by addr) to its serial, migrating the
// entry to be keyed by serial so it survives address changes and can share
// desired state with the FileStore. Returns the updated entry.
func (r *Registry) Attach(addr, serial string) (*PlugInfo, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p, ok := r.plugs[addr]
	if !ok {
		// Maybe already attached to this serial from an earlier address.
		if q, ok2 := r.plugs[serial]; ok2 {
			q.Addr = addr
			q.LastSeen = time.Now()
			cp := *q
			return &cp, r.save()
		}
		return nil, fmt.Errorf("zuli: no registry entry for %s", addr)
	}
	// Never clobber a different entry that already claims this serial: that
	// would silently merge two distinct plugs into one record.
	if q, ok2 := r.plugs[serial]; ok2 && q != p {
		return nil, fmt.Errorf("zuli: serial %s already belongs to the plug at %s", serial, q.Addr)
	}
	p.Serial = serial
	p.LastSeen = time.Now()
	delete(r.plugs, addr)
	r.plugs[serial] = p
	cp := *p
	return &cp, r.save()
}

// Rename sets the display name of the plug identified by serial-or-key.
func (r *Registry) Rename(serialOrKey, name string) (*PlugInfo, error) {
	if name == "" {
		return nil, fmt.Errorf("zuli: empty name")
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p, ok := r.plugs[serialOrKey]
	if !ok {
		return nil, fmt.Errorf("zuli: no registry entry for %q", serialOrKey)
	}
	p.Name = name
	cp := *p
	return &cp, r.save()
}

// SetPower records the last known on/off state of the plug stored under
// key. Unknown keys are ignored: recording power is best-effort bookkeeping.
func (r *Registry) SetPower(key string, on bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if p, ok := r.plugs[key]; ok {
		v := on
		p.Power = &v
		_ = r.save()
	}
}

// Find returns the plug stored under key (serial when known, else addr).
func (r *Registry) Find(key string) (PlugInfo, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p, ok := r.plugs[key]
	if !ok {
		return PlugInfo{}, false
	}
	return *p, true
}

// Path returns the registry file location.
func (r *Registry) Path() string { return r.path }

func (r *Registry) save() error {
	raw, err := json.MarshalIndent(r.plugs, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(r.path, raw, 0o644)
}

// randomNames generates playful two-word plug names.
var (
	nameAdjectives = []string{
		"cosy", "buzzing", "sleepy", "sparky", "mellow", "pluggy", "zappy",
		"bright", "cozy", "wobbly", "zesty", "humming", "fuzzy", "snug",
	}
	nameNouns = []string{
		"lamp", "beacon", "outlet", "socket", "spark", "glow", "plug",
		"bulb", "flash", "jolt", "ember", "lantern", "bolt", "beamy",
	}
)

// Key returns the registry map key for this plug: its serial once known,
// else the last address.
func (p PlugInfo) Key() string {
	if p.Serial != "" {
		return p.Serial
	}
	return p.Addr
}

// RandomPlugName returns a random friendly name, e.g. "cosy lantern".
func RandomPlugName() string {
	r := rand.New(rand.NewSource(time.Now().UnixNano()))
	return nameAdjectives[r.Intn(len(nameAdjectives))] + " " + nameNouns[r.Intn(len(nameNouns))]
}
