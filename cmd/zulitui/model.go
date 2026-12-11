// Model: Bubble Tea state for the zuli plug manager.
package main

import (
	"context"
	"fmt"
	"sort"
	"time"

	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/lsanwick/zuli-go/zuli"
)

type scanMsg []zuli.ScannedDevice
type scanErrMsg struct{ err error }
type opDoneMsg struct {
	kind string
	err  error
}
type tickMsg time.Time

const (
	scanWindow   = 6 * time.Second
	scanGap      = 2 * time.Second
	refreshEvery = 20 * time.Second
	maxLogLines  = 200
)

type Model struct {
	width, height int

	reg   *zuli.Registry
	store *zuli.FileStore
	w     *worker

	plugs []zuli.PlugInfo
	sel   int

	snap     snap
	scanning bool
	lastScan time.Time

	logs    []string
	status  string // transient one-line status (errors etc.)
	busy    bool   // a worker op is in flight
	helping bool

	input     textinput.Model // bottom command line
	renaming  bool
	renameKey string // registry key being renamed
	rename    textinput.Model

	hover       string // id of region under the mouse
	lastClickID string // for double-click detection on plug rows
	lastClickAt time.Time

	desired    zuli.DesiredState
	hasDesired bool

	regions []region // hit-test rects from the last View
}

func newModel(reg *zuli.Registry, store *zuli.FileStore) Model {
	in := textinput.New()
	in.Prompt = "› "
	in.CharLimit = 120

	rn := textinput.New()
	rn.Prompt = "rename: "
	rn.CharLimit = 60

	m := Model{reg: reg, store: store, w: newWorker(reg), input: in, rename: rn}
	m.reloadPlugs()
	return m
}

func (m *Model) reloadPlugs() {
	m.plugs = m.reg.List()
	sort.SliceStable(m.plugs, func(i, j int) bool {
		return m.plugs[i].LastSeen.After(m.plugs[j].LastSeen)
	})
	if m.sel >= len(m.plugs) {
		m.sel = max(0, len(m.plugs)-1)
	}
	// Keep the snapshot name in sync with renames.
	if m.snap.connected {
		if info, ok := m.reg.Find(m.snap.key); ok {
			m.snap.name = info.Name
		}
	}
}

func (m *Model) selected() (zuli.PlugInfo, bool) {
	if m.sel < 0 || m.sel >= len(m.plugs) {
		return zuli.PlugInfo{}, false
	}
	return m.plugs[m.sel], true
}

func (m *Model) log(format string, args ...any) {
	line := time.Now().Format("15:04:05") + " " + fmt.Sprintf(format, args...)
	m.logs = append(m.logs, line)
	if len(m.logs) > maxLogLines {
		m.logs = m.logs[len(m.logs)-maxLogLines:]
	}
}

// loadDesired pulls the stored desired state for the current snapshot's
// serial, if any.
func (m *Model) loadDesired() {
	m.hasDesired = false
	if m.snap.serial == "" {
		return
	}
	st, err := m.store.Load(m.snap.serial)
	if err != nil {
		return
	}
	m.desired = st
	m.hasDesired = true
}

// --- scanner -------------------------------------------------------------

// startScan kicks off one ScanAll; when it lands, Update schedules the next
// one. Scans never overlap, which keeps the darwin BLE backend happy.
func (m *Model) startScan() tea.Cmd {
	m.scanning = true
	return func() tea.Msg {
		ctx, cancel := context.WithTimeout(context.Background(), scanWindow+3*time.Second)
		defer cancel()
		devs, err := zuli.ScanAll(ctx, &zuli.ScanOptions{Timeout: scanWindow})
		if err != nil {
			return scanErrMsg{err: err}
		}
		return scanMsg(devs)
	}
}

func (m Model) Init() tea.Cmd {
	go m.w.run()
	return tea.Batch(m.startScan(), tick())
}

func tick() tea.Cmd {
	return tea.Tick(refreshEvery, func(t time.Time) tea.Msg { return tickMsg(t) })
}
