// Hub-level group operations: CRUD, membership, schedule fan-out and group
// power. Device work is serialized through the worker dispatch queue. Each
// member can hold its own live link, so members are walked without switching
// the connection: connect-if-needed, operate, keep the link.
package hub

import (
	"context"
	"fmt"

	"github.com/lsanwick/zuli-go/zuli"
)

// GroupResult is the per-member outcome of a group operation.
type GroupResult struct {
	Member string `json:"member"` // registry key
	Name   string `json:"name"`   // display name
	OK     bool   `json:"ok"`
	Error  string `json:"error,omitempty"`
}

// Groups lists all groups.
func (h *Hub) Groups() []Group { return h.groups.List() }

// CreateGroup makes an empty group.
func (h *Hub) CreateGroup(name string) (Group, error) {
	if _, ok := h.groups.Get(name); ok {
		return Group{}, fmt.Errorf("zuli-hub: group %q already exists", name)
	}
	g := Group{Name: name}
	if err := h.groups.Put(g); err != nil {
		return Group{}, err
	}
	g, _ = h.groups.Get(name)
	return g, nil
}

// DeleteGroup removes a group. Member plugs keep their (now orphaned)
// stored desired state.
func (h *Hub) DeleteGroup(name string) error {
	if _, ok := h.groups.Get(name); !ok {
		return fmt.Errorf("zuli-hub: group %q not found", name)
	}
	return h.groups.Delete(name)
}

// AssignPlug puts a plug into a group, removing it from any group it was
// in (one group per plug). The plug immediately receives the group's
// schedules in its stored desired state; a connected plug is synced right
// away. Plugs without a known serial are seeded on their next connect.
func (h *Hub) AssignPlug(key, groupName string) error {
	if _, ok := h.reg.Find(key); !ok {
		return fmt.Errorf("plug %q not in registry", key)
	}
	h.groups.RemoveMember(key)
	g, ok := h.groups.Get(groupName)
	if !ok {
		return fmt.Errorf("zuli-hub: group %q not found", groupName)
	}
	g.Members = append(g.Members, key)
	if err := h.groups.Put(g); err != nil {
		return err
	}
	// An empty group has nothing to seed yet — don't wipe the plug's
	// stored schedules. The connect hook seeds once the group gains one.
	if len(g.Schedules) > 0 {
		if err := h.applyGroupSchedulesToDesired(key, g.Schedules); err != nil {
			return err
		}
		if h.IsLinked(key) {
			_, err := h.SyncWithReport(key)
			return err
		}
	}
	return nil
}

// UnassignPlug removes a plug from whichever group it belongs to. Its
// stored desired state is left as-is.
func (h *Hub) UnassignPlug(key string) error {
	if _, ok := h.reg.Find(key); !ok {
		return fmt.Errorf("plug %q not in registry", key)
	}
	h.groups.RemoveMember(key)
	return nil
}

// GroupOf reports the group a plug belongs to.
func (h *Hub) GroupOf(key string) (Group, bool) { return h.groups.GroupOf(key) }

// SetGroupSchedules replaces a group's schedule list and pushes it to every
// member: stored desired state is updated and each member is synced in place,
// connecting one first only when it has no live link. Auto mode is turned
// off: this is a deliberate manual push.
func (h *Hub) SetGroupSchedules(name string, schedules []zuli.Schedule) ([]GroupResult, error) {
	g, ok := h.groups.Get(name)
	if !ok {
		return nil, fmt.Errorf("zuli-hub: group %q not found", name)
	}
	g.Schedules = schedules
	if err := g.validate(); err != nil {
		return nil, err
	}
	if err := h.groups.Put(g); err != nil {
		return nil, err
	}
	h.disableAutoForManualOp()
	var results []GroupResult
	for _, m := range g.Members {
		results = append(results, h.pushGroupSchedules(m, g.Schedules))
	}
	return results, nil
}

// GroupPower turns every member on or off. Each member is toggled in place
// on its live link; members without a link are connected first and the link
// is kept afterwards. Auto mode is turned off: this is a deliberate manual
// action.
func (h *Hub) GroupPower(name string, on bool) ([]GroupResult, error) {
	g, ok := h.groups.Get(name)
	if !ok {
		return nil, fmt.Errorf("zuli-hub: group %q not found", name)
	}
	h.disableAutoForManualOp()
	var results []GroupResult
	for _, m := range g.Members {
		results = append(results, h.toggleMember(m, on))
	}
	return results, nil
}

// disableAutoForManualOp turns auto mode off so the supervisor does not
// fight a manual group operation.
func (h *Hub) disableAutoForManualOp() {
	h.mu.Lock()
	h.autoEnabled = false
	h.autoNote = ""
	h.mu.Unlock()
}

// pushGroupSchedules applies one member's stored schedules and syncs the
// plug: in place when linked, otherwise connect → sync, keeping the link.
func (h *Hub) pushGroupSchedules(member string, schedules []zuli.Schedule) GroupResult {
	res := GroupResult{Member: member}
	info, ok := h.reg.Find(member)
	if !ok {
		res.Error = "plug not in registry"
		return res
	}
	res.Name = info.Name
	if err := h.applyGroupSchedulesToDesired(member, schedules); err != nil {
		res.Error = err.Error()
		return res
	}
	if !h.IsLinked(member) {
		if err := h.Connect(member); err != nil {
			res.Error = err.Error()
			return res
		}
	}
	if _, err := h.SyncWithReport(member); err != nil {
		res.Error = err.Error()
		return res
	}
	res.OK = true
	return res
}

// toggleMember turns one member on or off, connecting it first when it has
// no live link. The link is kept afterwards so repeat interactions are
// instant; members hold simultaneous links, so no switching happens.
func (h *Hub) toggleMember(member string, on bool) GroupResult {
	res := GroupResult{Member: member}
	info, ok := h.reg.Find(member)
	if !ok {
		res.Error = "plug not in registry"
		return res
	}
	res.Name = info.Name
	if !h.IsLinked(member) {
		// Connect keeps other plugs' links; it only replaces this plug's
		// own stale link if one exists.
		if err := h.Connect(member); err != nil {
			res.Error = err.Error()
			return res
		}
	}
	var err error
	if on {
		err = h.On(member, 0) // 0 = use the plug's configured brightness
	} else {
		err = h.Off(member)
	}
	if err != nil {
		res.Error = err.Error()
		return res
	}
	res.OK = true
	return res
}

// applyGroupSchedulesToDesired replaces a plug's stored schedules with the
// given list, keeping its other desired fields (brightness, clock sync).
// Plugs without a known serial are skipped; the connect hook seeds them
// when they next connect.
func (h *Hub) applyGroupSchedulesToDesired(key string, schedules []zuli.Schedule) error {
	serial := h.serialFor(key)
	if serial == "" {
		return nil
	}
	desired, err := h.store.Load(serial)
	if err != nil {
		desired = zuli.DefaultState()
	}
	desired.Schedules = append([]zuli.Schedule(nil), schedules...)
	if err := desired.Validate(); err != nil {
		return err
	}
	return h.store.Save(serial, desired)
}

// serialFor resolves a plug's serial from the registry entry or its live
// link; "" when not known yet.
func (h *Hub) serialFor(key string) string {
	info, ok := h.reg.Find(key)
	if !ok {
		return ""
	}
	if info.Serial != "" {
		return info.Serial
	}
	if l := h.resolveLink(key); l != nil {
		l.mu.Lock()
		defer l.mu.Unlock()
		return l.st.serial
	}
	return ""
}

// groupHookOnConnect runs after a successful connect. It migrates stale
// addr keys in group membership to the fresh serial key and, when the plug
// belongs to a group, seeds its stored desired state with the group's
// schedules and syncs the plug. Errors are non-fatal: the connect itself
// succeeded, and the next sync or group push can repair.
func (h *Hub) groupHookOnConnect(ctx context.Context, l *link, lookupKeys []string, serial string) error {
	var g Group
	var ok bool
	for _, k := range lookupKeys {
		if k == "" {
			continue
		}
		if g, ok = h.groups.GroupOf(k); ok {
			break
		}
	}
	if ok && serial != "" {
		for _, k := range lookupKeys {
			h.groups.MigrateMember(k, serial)
		}
		if g, ok = h.groups.Get(g.Name); !ok {
			return nil
		}
	}
	if !ok || serial == "" || len(g.Schedules) == 0 {
		return nil
	}
	desired, err := h.store.Load(serial)
	if err != nil {
		desired = zuli.DefaultState()
	}
	if scheduleKeysEqual(desired.Schedules, g.Schedules) {
		return nil // already seeded; nothing to push
	}
	desired.Schedules = append([]zuli.Schedule(nil), g.Schedules...)
	if err := desired.Validate(); err != nil {
		return err
	}
	if err := h.store.Save(serial, desired); err != nil {
		return err
	}
	rep, err := zuli.Sync(ctx, l.dev, desired)
	if err != nil {
		return err
	}
	l.mu.Lock()
	r := syncReportDTO(rep)
	l.st.lastSync = &r
	l.mu.Unlock()
	return nil
}

// scheduleKeysEqual compares two schedule lists by device identity key.
func scheduleKeysEqual(a, b []zuli.Schedule) bool {
	ka, kb := scheduleKeySet(a), scheduleKeySet(b)
	if ka == nil || kb == nil || len(ka) != len(kb) {
		return false
	}
	for k := range ka {
		if !kb[k] {
			return false
		}
	}
	return true
}

func scheduleKeySet(ss []zuli.Schedule) map[string]bool {
	out := make(map[string]bool, len(ss))
	for _, s := range ss {
		rec, err := s.Record()
		if err != nil {
			return nil
		}
		out[rec.Key()] = true
	}
	return out
}
