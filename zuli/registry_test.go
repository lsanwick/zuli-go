package zuli

import (
	"path/filepath"
	"testing"
)

func tempRegistry(t *testing.T) *Registry {
	t.Helper()
	r, err := OpenRegistry(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRegistryTouchNewAndKnown(t *testing.T) {
	r := tempRegistry(t)
	p1, isNew, err := r.Touch("addr-1")
	if err != nil || !isNew || p1.Name == "" {
		t.Fatalf("first touch: %+v isNew=%v err=%v", p1, isNew, err)
	}
	p2, isNew, err := r.Touch("addr-1")
	if err != nil || isNew {
		t.Fatalf("second touch should be known: %+v isNew=%v err=%v", p2, isNew, err)
	}
	if p2.Name != p1.Name || !p2.LastSeen.After(p1.LastSeen) && !p2.LastSeen.Equal(p1.LastSeen) {
		t.Fatalf("name/lastseen mismatch: %+v vs %+v", p1, p2)
	}
	p3, isNew, err := r.Touch("addr-2")
	if err != nil || !isNew {
		t.Fatalf("third touch: %+v isNew=%v err=%v", p3, isNew, err)
	}
	if len(r.List()) != 2 {
		t.Fatalf("want 2 plugs, got %d", len(r.List()))
	}
}

func TestRegistryAttachMigratesKeyToSerial(t *testing.T) {
	r := tempRegistry(t)
	p, _, err := r.Touch("addr-9")
	if err != nil {
		t.Fatal(err)
	}
	q, err := r.Attach("addr-9", "ZSP123")
	if err != nil {
		t.Fatal(err)
	}
	if q.Serial != "ZSP123" || q.Addr != "addr-9" || q.Name != p.Name {
		t.Fatalf("attach result: %+v", q)
	}
	// Attaching again with a new address for the same serial updates addr.
	q2, err := r.Attach("addr-10", "ZSP123")
	if err != nil {
		t.Fatal(err)
	}
	if q2.Addr != "addr-10" || q2.Serial != "ZSP123" {
		t.Fatalf("re-attach result: %+v", q2)
	}
	list := r.List()
	if len(list) != 1 || list[0].Serial != "ZSP123" {
		t.Fatalf("list after attach: %+v", list)
	}
}

func TestRegistryRenameAndPersist(t *testing.T) {
	dir := t.TempDir()
	r, err := OpenRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	p, _, err := r.Touch("addr-1")
	if err != nil {
		t.Fatal(err)
	}
	key := p.Addr
	if _, err := r.Rename(key, "Kitchen Lamp"); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Rename(key, ""); err == nil {
		t.Fatal("empty rename should fail")
	}
	// Reopen and verify persistence.
	r2, err := OpenRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	list := r2.List()
	if len(list) != 1 || list[0].Name != "Kitchen Lamp" {
		t.Fatalf("reloaded: %+v", list)
	}
	_ = filepath.Join(dir, "registry.json")
}

func TestRandomPlugName(t *testing.T) {
	a, b := RandomPlugName(), RandomPlugName()
	if a == "" || b == "" {
		t.Fatal("empty name")
	}
}
