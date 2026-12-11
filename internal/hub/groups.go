// Persistent plug groups: a group is a named set of plugs that share one
// schedule list. The group is the source of truth for its members'
// schedules — members receive exactly the group's schedules (joining a
// group seeds them, editing the group replaces them), and group power
// toggles every member. Each plug belongs to at most one group.
package hub

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/lsanwick/zuli-go/zuli"
)

// Group is the JSON view of a plug group.
type Group struct {
	Name      string          `json:"name"`
	Members   []string        `json:"members"` // registry keys of member plugs
	Schedules []zuli.Schedule `json:"schedules"`
	UpdatedAt time.Time       `json:"updated_at"`
}

// validate checks the group's own fields (name and schedule list).
func (g Group) validate() error {
	if g.Name == "" || len(g.Name) > 40 {
		return fmt.Errorf("zuli-hub: group name must be 1-40 characters")
	}
	if strings.ContainsRune(g.Name, '/') {
		return fmt.Errorf("zuli-hub: group name must not contain '/'")
	}
	if len(g.Schedules) > zuli.MaxSchedules {
		return fmt.Errorf("zuli-hub: %d schedules exceeds device maximum %d", len(g.Schedules), zuli.MaxSchedules)
	}
	for _, s := range g.Schedules {
		if err := s.Validate(); err != nil {
			return err
		}
	}
	return nil
}

// groupDoc is the on-disk shape of groups.json.
type groupDoc struct {
	Groups map[string]*Group `json:"groups"`
}

// GroupStore persists groups in a single JSON file (groups.json) in the
// state directory. All methods are safe for concurrent use.
type GroupStore struct {
	mu     sync.Mutex
	path   string
	groups map[string]*Group
}

// OpenGroupStore loads groups from filepath.Join(dir, "groups.json"),
// creating it (empty) if missing.
func OpenGroupStore(dir string) (*GroupStore, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fmt.Errorf("zuli-hub: state dir: %w", err)
	}
	gs := &GroupStore{path: filepath.Join(dir, "groups.json"), groups: map[string]*Group{}}
	raw, err := os.ReadFile(gs.path)
	if err != nil {
		if os.IsNotExist(err) {
			return gs, nil
		}
		return nil, fmt.Errorf("zuli-hub: read groups: %w", err)
	}
	var doc groupDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("zuli-hub: parse groups: %w", err)
	}
	for name, g := range doc.Groups {
		if g == nil {
			continue
		}
		g.Name = name
		gs.groups[name] = g
	}
	return gs, nil
}

// List returns all groups sorted by name.
func (gs *GroupStore) List() []Group {
	gs.mu.Lock()
	defer gs.mu.Unlock()
	out := make([]Group, 0, len(gs.groups))
	for _, g := range gs.groups {
		out = append(out, cloneGroup(*g))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// Get returns the named group.
func (gs *GroupStore) Get(name string) (Group, bool) {
	gs.mu.Lock()
	defer gs.mu.Unlock()
	g, ok := gs.groups[name]
	if !ok {
		return Group{}, false
	}
	return cloneGroup(*g), true
}

// Put validates and stores a group, replacing any group of the same name.
func (gs *GroupStore) Put(g Group) error {
	if err := g.validate(); err != nil {
		return err
	}
	g.UpdatedAt = time.Now()
	gs.mu.Lock()
	gs.groups[g.Name] = &g
	err := gs.save()
	gs.mu.Unlock()
	return err
}

// Delete removes a group. Missing groups are not an error.
func (gs *GroupStore) Delete(name string) error {
	gs.mu.Lock()
	defer gs.mu.Unlock()
	delete(gs.groups, name)
	return gs.save()
}

// GroupOf returns the group whose member list contains the given registry
// key, if any.
func (gs *GroupStore) GroupOf(memberKey string) (Group, bool) {
	gs.mu.Lock()
	defer gs.mu.Unlock()
	for _, g := range gs.groups {
		for _, m := range g.Members {
			if m == memberKey {
				return cloneGroup(*g), true
			}
		}
	}
	return Group{}, false
}

// RemoveMember drops a plug key from every group. It returns the names of
// the groups it removed the key from.
func (gs *GroupStore) RemoveMember(memberKey string) []string {
	gs.mu.Lock()
	defer gs.mu.Unlock()
	var touched []string
	for name, g := range gs.groups {
		kept := g.Members[:0:0]
		removed := false
		for _, m := range g.Members {
			if m == memberKey {
				removed = true
				continue
			}
			kept = append(kept, m)
		}
		if removed {
			g.Members = kept
			g.UpdatedAt = time.Now()
			touched = append(touched, name)
		}
	}
	if len(touched) > 0 {
		_ = gs.save()
	}
	return touched
}

// MigrateMember renames a member key across all groups (used when a
// registry entry is re-keyed from BLE addr to serial).
func (gs *GroupStore) MigrateMember(oldKey, newKey string) {
	if oldKey == newKey || oldKey == "" || newKey == "" {
		return
	}
	gs.mu.Lock()
	defer gs.mu.Unlock()
	touched := false
	for _, g := range gs.groups {
		for i, m := range g.Members {
			if m == oldKey {
				g.Members[i] = newKey
				touched = true
			}
		}
	}
	if touched {
		_ = gs.save()
	}
}

// save writes groups.json; callers hold gs.mu.
func (gs *GroupStore) save() error {
	doc := groupDoc{Groups: map[string]*Group{}}
	for name, g := range gs.groups {
		cp := cloneGroup(*g)
		doc.Groups[name] = &cp
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(gs.path, raw, 0o644)
}

// cloneGroup deep-copies a group, normalizing nil slices to empty ones so
// the JSON view never contains null members/schedules.
func cloneGroup(g Group) Group {
	out := g
	out.Members = append(make([]string, 0, len(g.Members)), g.Members...)
	out.Schedules = append(make([]zuli.Schedule, 0, len(g.Schedules)), g.Schedules...)
	return out
}
