// Update: key/mouse/message handling.
package main

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/charmbracelet/bubbletea"
	"github.com/lsanwick/zuli-go/zuli"
)

func (m Model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {

	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
		return m, nil

	case tea.KeyMsg:
		return m.key(msg)

	case tea.MouseMsg:
		return m.mouse(msg)

	case scanMsg:
		m.scanning = false
		m.lastScan = time.Now()
		for _, d := range msg {
			p, isNew, err := m.reg.Touch(d.Addr)
			if err != nil {
				m.log("registry error: %v", err)
				continue
			}
			if isNew {
				m.log("found new plug %q at %s (rssi %d)", p.Name, shortAddr(d.Addr), d.Advert.RSSI)
			}
		}
		m.reloadPlugs()
		// Don't scan while connected: the plug stops advertising once
		// connected, and scanning can interfere with the live session.
		if m.snap.connected {
			return m, nil
		}
		return m, m.startScan()

	case scanErrMsg:
		m.scanning = false
		m.lastScan = time.Now()
		m.status = msg.err.Error()
		m.log("%v", msg.err)
		if m.snap.connected {
			return m, nil
		}
		return m, m.startScan()

	case opDoneMsg:
		m.busy = false
		m.snap = m.w.snapshot()
		switch {
		case msg.err != nil:
			m.status = msg.err.Error()
			m.log("%s failed: %v", msg.kind, msg.err)
		default:
			m.log("%s ok", msg.kind)
		}
		if msg.kind == "connect" && m.snap.connected {
			m.loadDesired()
			m.log("connected to %s (serial %s)", m.snap.name, orNone(m.snap.serial))
		}
		if msg.kind == "sync" && m.snap.lastSync != nil {
			m.log("sync: %s", describeSync(*m.snap.lastSync))
		}
		if msg.kind == "disconnect" && !m.snap.connected && !m.scanning {
			// Resume scanning after disconnect.
			return m, m.startScan()
		}
		return m, nil

	case tickMsg:
		var cmds []tea.Cmd
		cmds = append(cmds, tick())
		if m.snap.connected && !m.busy {
			cmds = append(cmds, m.do("refresh", m.w.opRefresh()))
		}
		return m, tea.Batch(cmds...)
	}

	// Rename input swallows keys while active.
	if m.renaming {
		var cmd tea.Cmd
		m.rename, cmd = m.rename.Update(msg)
		return m, cmd
	}
	if !m.helping {
		var cmd tea.Cmd
		m.input, cmd = m.input.Update(msg)
		return m, cmd
	}
	return m, nil
}

// key handles keyboard input.
func (m Model) key(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	s := msg.String()
	if m.renaming {
		switch s {
		case "enter":
			name := strings.TrimSpace(m.rename.Value())
			if name != "" {
				if _, err := m.reg.Rename(m.renameKey, name); err == nil {
					m.log("renamed to %q", name)
					m.reloadPlugs()
				} else {
					m.status = err.Error()
				}
			}
			m.renaming = false
			return m, nil
		case "esc":
			m.renaming = false
			return m, nil
		}
		var cmd tea.Cmd
		m.rename, cmd = m.rename.Update(msg)
		return m, cmd
	}

	switch s {
	case "q", "ctrl+c":
		return m, tea.Quit
	case "?":
		m.helping = !m.helping
		return m, nil
	}
	if m.helping {
		if s == "esc" || s == "enter" {
			m.helping = false
		}
		return m, nil
	}

	// Command line gets priority for text-ish keys.
	if m.inputFocused() {
		if s == "esc" {
			m.input.Blur()
			return m, nil
		}
		if s == "enter" {
			line := strings.TrimSpace(m.input.Value())
			m.input.SetValue("")
			if line != "" {
				return m, m.runCommand(line)
			}
			return m, nil
		}
		var cmd tea.Cmd
		m.input, cmd = m.input.Update(msg)
		return m, cmd
	}

	switch s {
	case "up", "k":
		if m.sel > 0 {
			m.sel--
		}
	case "down", "j":
		if m.sel < len(m.plugs)-1 {
			m.sel++
		}
	case "i":
		// Focus the command line.
		m.input.Focus()
		m.input.CursorEnd()
	case "n":
		if info, ok := m.selected(); ok {
			m.rename.SetValue(info.Name)
			m.renameKey = info.Key()
			m.rename.Focus()
			m.renaming = true
			return m, nil
		}
	case "c":
		if info, ok := m.selected(); ok && !m.snap.connected {
			return m, m.do("connect", m.w.opConnect(info.Key()))
		}
	case "x":
		if m.snap.connected && !m.busy {
			return m, m.do("disconnect", m.w.opDisconnect())
		}
	case "o":
		if m.snap.connected && !m.busy {
			return m, m.do("on", m.w.opOn(m.snap.brightness))
		}
	case "f":
		if m.snap.connected && !m.busy {
			return m, m.do("off", m.w.opOff())
		}
	case "t":
		if m.snap.connected && !m.busy {
			b := m.snap.brightness
			if !m.snap.on || b == 0 {
				b = 100
			}
			return m, m.do("on", m.w.opOn(b))
		}
	case "r":
		if m.snap.connected && !m.busy {
			return m, m.do("refresh", m.w.opRefresh())
		}
	case "S":
		if m.snap.connected && !m.busy {
			return m, m.do("sync", m.w.opSync(m.store))
		}
	case "g":
		if m.snap.connected && !m.busy {
			return m, m.do("schedules", m.w.opSchedules())
		}
	case "+", "=":
		return m.bumpBrightness(10)
	case "-":
		return m.bumpBrightness(-10)
	}
	return m, nil
}

// bumpBrightness changes desired brightness (persisted) and applies it live
// when connected.
func (m Model) bumpBrightness(delta int) (tea.Model, tea.Cmd) {
	if !m.hasDesired {
		m.status = "no stored desired state — connect once, then 'init' a default"
		return m, nil
	}
	b := m.desired.Brightness + delta
	if b < 0 {
		b = 0
	}
	if b > 100 {
		b = 100
	}
	m.desired.Brightness = b
	if err := m.saveDesired(); err != nil {
		m.status = err.Error()
		return m, nil
	}
	if m.snap.connected && !m.busy && m.snap.on {
		return m, m.do("on", m.w.opOn(b))
	}
	return m, nil
}

func (m Model) inputFocused() bool {
	return m.input.Focused()
}

// --- mouse ----------------------------------------------------------------

func (m Model) mouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	switch msg.Action {
	case tea.MouseActionPress:
		if msg.Button == tea.MouseButtonWheelUp {
			if m.sel > 0 {
				m.sel--
			}
			return m, nil
		}
		if msg.Button == tea.MouseButtonWheelDown {
			if m.sel < len(m.plugs)-1 {
				m.sel++
			}
			return m, nil
		}
		if msg.Button != tea.MouseButtonLeft {
			return m, nil
		}
		if id := m.regionAt(msg.X, msg.Y); id != "" {
			return m.click(m.regionById(id), msg.X)
		}
	case tea.MouseActionMotion:
		id := m.regionAt(msg.X, msg.Y)
		if id != m.hover {
			m.hover = id
			return m, nil // re-render with hover highlight
		}
	}
	return m, nil
}

// regionAt returns the id of the topmost region containing (x, y).
func (m Model) regionAt(x, y int) string {
	for _, r := range m.regions {
		if r.contains(x, y) {
			return r.id
		}
	}
	return ""
}

// regionById returns the region with the given id.
func (m Model) regionById(id string) region {
	for _, r := range m.regions {
		if r.id == id {
			return r
		}
	}
	return region{}
}

func (m Model) click(r region, x int) (tea.Model, tea.Cmd) {
	switch {
	case r.id == "help-close" || (m.helping && r.id == "body"):
		m.helping = false
		return m, nil
	case strings.HasPrefix(r.id, "plug:"):
		i, _ := strconv.Atoi(r.id[len("plug:"):])
		now := time.Now()
		// Double-click on the selected plug connects to it.
		if m.sel == i && m.lastClickID == r.id && now.Sub(m.lastClickAt) < 500*time.Millisecond {
			m.lastClickID = ""
			if !m.snap.connected && !m.busy {
				return m, m.do("connect", m.w.opConnect(m.plugs[i].Key()))
			}
			return m, nil
		}
		m.lastClickID = r.id
		m.lastClickAt = now
		m.sel = i
		return m, nil
	case r.id == "input":
		m.input.Focus()
		return m, nil
	case r.id == "btn-connect" || r.id == "btn-disconnect":
		if m.busy {
			return m, nil
		}
		if r.id == "btn-connect" {
			if info, ok := m.selected(); ok && !m.snap.connected {
				return m, m.do("connect", m.w.opConnect(info.Key()))
			}
		} else if m.snap.connected {
			return m, m.do("disconnect", m.w.opDisconnect())
		}
		return m, nil
	case r.id == "btn-on":
		if m.snap.connected && !m.busy {
			return m, m.do("on", m.w.opOn(m.snap.brightness))
		}
	case r.id == "btn-off":
		if m.snap.connected && !m.busy {
			return m, m.do("off", m.w.opOff())
		}
	case r.id == "btn-refresh":
		if m.snap.connected && !m.busy {
			return m, m.do("refresh", m.w.opRefresh())
		}
	case r.id == "btn-sync":
		if m.snap.connected && !m.busy {
			return m, m.do("sync", m.w.opSync(m.store))
		}
	case r.id == "btn-schedules":
		if m.snap.connected && !m.busy {
			return m, m.do("schedules", m.w.opSchedules())
		}
	case r.id == "btn-rename":
		if info, ok := m.selected(); ok {
			m.rename.SetValue(info.Name)
			m.renameKey = info.Key()
			m.rename.Focus()
			m.renaming = true
		}
	case r.id == "bright":
		// Click position along the bar sets brightness.
		if r.w > 0 && m.hasDesired {
			pct := (x - r.x) * 100 / r.w
			if pct < 0 {
				pct = 0
			}
			if pct > 100 {
				pct = 100
			}
			m.desired.Brightness = int(pct)
			if err := m.saveDesired(); err == nil && m.snap.connected && !m.busy && m.snap.on {
				return m, m.do("on", m.w.opOn(int(pct)))
			}
		}
	}
	return m, nil
}

// --- dispatch & commands ---------------------------------------------------

// do marks busy and tags an op's reply for the snapshot refresh.
func (m *Model) do(kind string, cmd func() tea.Msg) tea.Cmd {
	m.busy = true
	m.status = ""
	return cmd
}

func (m *Model) saveDesired() error {
	if m.snap.serial == "" {
		return fmt.Errorf("no serial known yet — connect once first")
	}
	m.desired.UpdatedAt = time.Now()
	if err := m.store.Save(m.snap.serial, m.desired); err != nil {
		return err
	}
	m.hasDesired = true
	m.log("saved desired state for %s", m.snap.serial)
	return nil
}

// runCommand interprets the bottom command line.
func (m Model) runCommand(line string) tea.Cmd {
	fields := strings.Fields(line)
	cmd := strings.ToLower(fields[0])
	rest := strings.TrimSpace(line[len(fields[0]):])

	switch cmd {
	case "on":
		b := m.snap.brightness
		if b == 0 {
			b = 100
		}
		if len(fields) > 1 {
			if v, err := strconv.Atoi(fields[1]); err == nil && v >= 0 && v <= 100 {
				b = v
			} else {
				m.status = "brightness must be 0-100"
				return nil
			}
		}
		if !m.snap.connected {
			m.status = "not connected"
			return nil
		}
		return m.do("on", m.w.opOn(b))
	case "off":
		if !m.snap.connected {
			m.status = "not connected"
			return nil
		}
		return m.do("off", m.w.opOff())
	case "sync":
		if !m.snap.connected {
			m.status = "not connected"
			return nil
		}
		return m.do("sync", m.w.opSync(m.store))
	case "refresh":
		if !m.snap.connected {
			m.status = "not connected"
			return nil
		}
		return m.do("refresh", m.w.opRefresh())
	case "schedules":
		if !m.snap.connected {
			m.status = "not connected"
			return nil
		}
		return m.do("schedules", m.w.opSchedules())
	case "init":
		if m.snap.serial == "" {
			m.status = "no serial known yet — connect once first"
			return nil
		}
		m.desired = zuli.DefaultState()
		if err := m.saveDesired(); err != nil {
			m.status = err.Error()
			return nil
		}
		return nil
	case "show":
		if !m.hasDesired {
			m.status = "no stored desired state"
			return nil
		}
		m.log("desired: %s", describeState(m.desired))
		return nil
	case "add":
		return m.cmdAddSchedule(rest)
	case "del":
		return m.cmdDelSchedule(rest)
	case "rename":
		if len(fields) < 2 {
			m.status = "usage: rename <name>"
			return nil
		}
		key := m.snap.key
		if info, ok := m.selected(); ok {
			key = info.Key()
		}
		name := strings.TrimSpace(rest)
		if _, err := m.reg.Rename(key, name); err != nil {
			m.status = err.Error()
			return nil
		}
		m.log("renamed to %q", name)
		m.reloadPlugs()
		return nil
	default:
		m.status = fmt.Sprintf("unknown command %q (type 'help')", cmd)
		return nil
	}
}

// cmdAddSchedule parses "off 22:30 daily" / "on 6:30 mon,tue,wed".
func (m Model) cmdAddSchedule(rest string) tea.Cmd {
	fields := strings.Fields(rest)
	if len(fields) != 3 {
		m.status = "usage: add <on|off> <HH:MM> <days> — e.g. add off 22:30 daily"
		return nil
	}
	var action zuli.Action
	switch strings.ToLower(fields[0]) {
	case "on":
		action = zuli.ActionTurnOn
	case "off":
		action = zuli.ActionTurnOff
	default:
		m.status = "action must be on or off"
		return nil
	}
	var hh, mm int
	if _, err := fmt.Sscanf(fields[1], "%d:%d", &hh, &mm); err != nil || hh > 23 || mm > 59 {
		m.status = "time must be HH:MM"
		return nil
	}
	wd, err := parseDays(fields[2])
	if err != nil {
		m.status = err.Error()
		return nil
	}
	if !m.hasDesired {
		m.desired = zuli.DefaultState()
	}
	s := zuli.Schedule{Action: action, Hour: hh, Minute: mm, Weekdays: wd, Enabled: true}
	if err := s.Validate(); err != nil {
		m.status = err.Error()
		return nil
	}
	m.desired.Schedules = append(m.desired.Schedules, s)
	if err := m.saveDesired(); err != nil {
		m.status = err.Error()
		return nil
	}
	m.log("added schedule %s %02d:%02d %s (saved; sync to apply)", action, hh, mm, fields[2])
	return nil
}

func (m Model) cmdDelSchedule(rest string) tea.Cmd {
	fields := strings.Fields(rest)
	if len(fields) != 1 {
		m.status = "usage: del <index>"
		return nil
	}
	i, err := strconv.Atoi(fields[0])
	if err != nil || i < 0 || i >= len(m.desired.Schedules) {
		m.status = "schedule index out of range"
		return nil
	}
	m.desired.Schedules = append(m.desired.Schedules[:i], m.desired.Schedules[i+1:]...)
	if err := m.saveDesired(); err != nil {
		m.status = err.Error()
		return nil
	}
	m.log("removed schedule %d (saved; sync to apply)", i)
	return nil
}

// parseDays parses "daily", "weekdays", "weekend" or a comma list of
// mon,tue,wed,thu,fri,sat,sun.
func parseDays(s string) ([7]bool, error) {
	var wd [7]bool
	switch strings.ToLower(s) {
	case "daily", "every":
		for i := range wd {
			wd[i] = true
		}
		return wd, nil
	case "weekdays":
		wd[0], wd[1], wd[2], wd[3], wd[4] = true, true, true, true, true
		return wd, nil
	case "weekend":
		wd[5], wd[6] = true, true
		return wd, nil
	}
	names := map[string]int{"mon": 0, "tue": 1, "wed": 2, "thu": 3, "fri": 4, "sat": 5, "sun": 6}
	for _, p := range strings.Split(strings.ToLower(s), ",") {
		i, ok := names[strings.TrimSpace(p)]
		if !ok {
			return wd, fmt.Errorf("bad day %q (use daily/weekdays/weekend or mon,sun,...)", p)
		}
		wd[i] = true
	}
	if wd == [7]bool{} {
		return wd, fmt.Errorf("no days selected")
	}
	return wd, nil
}
