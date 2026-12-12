// Hub-level group operations: CRUD, membership, schedule fan-out and group
// power. Device work is serialized through the worker dispatch queue and
// members are walked one at a time (the plug only advertises while
// disconnected, and only one BLE connection exists at a time).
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
		if h.connectedKey() == key {
			_, err := h.SyncWithReport()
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
// member: stored desired state is updated, connected members are synced in
// place, disconnected members are connected, synced, then disconnected —
// one at a time. Auto mode is turned off: this is a deliberate manual push.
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

// GroupPower turns every member on or off. Connected members are toggled
// in place; disconnected members are connected, toggled, then disconnected.
// Auto mode is turned off: this is a deliberate manual action.
func (h *Hub) GroupPower(name string, on bool) ([]GroupResult, error) {
	g, ok := h.groups.Get(name)
	if !ok {
		return nil, fmt.Errorf("zuli-hub: group %q not found", name)
	}
	h.disableAutoForManualOp()
	var results []GroupResult
	for _, m := range g.Members {
		results = append(results, h.toggleMember(m, on, false))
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
// plug: in place when connected, otherwise connect → sync → disconnect.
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
	wasConnected := h.connectedKey() == member
	if !wasConnected {
		if err := h.Connect(member); err != nil {
			res.Error = err.Error()
			return res
		}
	}
	if _, err := h.SyncWithReport(); err != nil {
		res.Error = err.Error()
		if !wasConnected {
			_ = h.Disconnect()
		}
		return res
	}
	if !wasConnected {
		if err := h.Disconnect(); err != nil {
			res.Error = err.Error()
			return res
		}
	}
	res.OK = true
	return res
}

// toggleMember turns one member on or off, connecting it first if needed.
// With stay=true (single-plug power) the link is kept afterwards so repeat
// interactions are instant; with stay=false (group operations) the member is
// disconnected again after the toggle, since a group walks every member in
// turn and only one plug can hold the single BLE connection.
func (h *Hub) toggleMember(member string, on, stay bool) GroupResult {
	res := GroupResult{Member: member}
	info, ok := h.reg.Find(member)
	if !ok {
		res.Error = "plug not in registry"
		return res
	}
	res.Name = info.Name
	wasConnected := h.connectedKey() == member
	if !wasConnected {
		// Connect switches away from any currently connected plug.
		if err := h.Connect(member); err != nil {
			res.Error = err.Error()
			return res
		}
	}
	var err error
	if on {
		err = h.On(0) // 0 = use the plug's configured brightness
	} else {
		err = h.Off()
	}
	if err != nil {
		res.Error = err.Error()
		if !stay && !wasConnected {
			_ = h.dropConnection()
		}
		return res
	}
	if !stay && !wasConnected {
		if err := h.Disconnect(); err != nil {
			res.Error = err.Error()
			return res
		}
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

// serialFor resolves a plug's serial from the registry entry or the live
// snapshot; "" when not known yet.
func (h *Hub) serialFor(key string) string {
	info, ok := h.reg.Find(key)
	if !ok {
		return ""
	}
	if info.Serial != "" {
		return info.Serial
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.st.Connected && h.st.Key == key {
		return h.st.Serial
	}
	return ""
}

// groupHookOnConnect runs after a successful connect. It migrates stale
// addr keys in group membership to the fresh serial key and, when the plug
// belongs to a group, seeds its stored desired state with the group's
// schedules and syncs the plug. Errors are non-fatal: the connect itself
// succeeded, and the next sync or group push can repair.
func (h *Hub) groupHookOnConnect(ctx context.Context, dev *zuli.Device, lookupKeys []string, serial string) error {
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
	rep, err := zuli.Sync(ctx, dev, desired)
	if err != nil {
		return err
	}
	h.mu.Lock()
	r := syncReportDTO(rep)
	h.st.LastSync = &r
	h.mu.Unlock()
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
