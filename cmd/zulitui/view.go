// View: rendering and mouse hit regions.
package main

import (
	"fmt"
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
	"github.com/lsanwick/zuli-go/zuli"
)

// region is a clickable rectangle recorded during rendering.
type region struct {
	id         string
	x, y, w, h int
}

func (r region) contains(px, py int) bool {
	return px >= r.x && px < r.x+r.w && py >= r.y && py < r.y+r.h
}

var (
	styleTitle = lipgloss.NewStyle().Bold(true).Foreground(lipgloss.Color("99"))
	styleSel   = lipgloss.NewStyle().Background(lipgloss.Color("236")).Bold(true)
	styleHover = lipgloss.NewStyle().Background(lipgloss.Color("234"))
	styleOn    = lipgloss.NewStyle().Foreground(lipgloss.Color("46"))
	styleOff   = lipgloss.NewStyle().Foreground(lipgloss.Color("244"))
	styleDim   = lipgloss.NewStyle().Foreground(lipgloss.Color("244"))
	// Buttons are single-line blocks (padding, no border) so each one
	// occupies exactly one row and its hit region matches what is drawn.
	styleBtn         = lipgloss.NewStyle().Padding(0, 2).Foreground(lipgloss.Color("39")).Background(lipgloss.Color("237"))
	styleBtnHover    = lipgloss.NewStyle().Padding(0, 2).Bold(true).Foreground(lipgloss.Color("255")).Background(lipgloss.Color("240"))
	styleBtnSel      = lipgloss.NewStyle().Padding(0, 2).Bold(true).Foreground(lipgloss.Color("214")).Background(lipgloss.Color("237"))
	styleBtnSelHover = lipgloss.NewStyle().Padding(0, 2).Bold(true).Foreground(lipgloss.Color("214")).Background(lipgloss.Color("240"))
	styleLog         = lipgloss.NewStyle().Foreground(lipgloss.Color("248"))
	styleStatus      = lipgloss.NewStyle().Foreground(lipgloss.Color("214"))
	stylePaneHdr     = lipgloss.NewStyle().Bold(true).Underline(true)
)

const (
	listWidth = 34
	logHeight = 8
)

func (m Model) View() string {
	m.regions = nil
	w := max(m.width, 60)
	h := max(m.height, 20)

	// Help overlay replaces everything; don't record hidden regions.
	if m.helping {
		return m.renderHelp(w, h)
	}

	// Layout: header(1) + body(h-1-logHeight-2) + log(logHeight) + input(1).
	bodyH := h - 1 - logHeight - 2
	detailW := w - listWidth

	header := m.renderHeader(w)
	body := lipgloss.JoinHorizontal(lipgloss.Top,
		m.renderList(listWidth, bodyH, 0, 1),
		m.renderDetail(detailW, bodyH, listWidth, 1),
	)
	logPane := m.renderLog(w, logHeight)
	inputLine := m.input.View()

	view := lipgloss.JoinVertical(lipgloss.Left, header, body, logPane, inputLine)
	if m.status != "" {
		view += "\n" + styleStatus.Render("status: "+m.status)
	}
	// The command line (last row of the layout) is click-to-focus.
	m.regions = append(m.regions, region{id: "input", x: 0, y: h - 2, w: w, h: 1})
	return view
}

func (m Model) renderHeader(w int) string {
	scan := "idle"
	if m.scanning {
		scan = "scanning…"
	}
	title := styleTitle.Render("zuli plugs")
	right := styleDim.Render(fmt.Sprintf("%s  %d plugs  last scan %s",
		scan, len(m.plugs), ago(m.lastScan)))
	gap := w - lipgloss.Width(title) - lipgloss.Width(right)
	if gap < 1 {
		gap = 1
	}
	return title + strings.Repeat(" ", gap) + right
}

// renderList renders the plug list pane. (x0, y0) is the pane's absolute
// screen origin; hit regions are recorded in absolute coordinates.
func (m Model) renderList(w, h, x0, y0 int) string {
	var lines []string
	lines = append(lines, stylePaneHdr.Render(fmt.Sprintf(" PLUGS (%d) ", len(m.plugs))))
	for i, p := range m.plugs {
		id := fmt.Sprintf("plug:%d", i)
		mark := " "
		if m.snap.connected && m.snap.key == p.Key() {
			mark = "●" // connected
		}
		nameLine := fmt.Sprintf("%s %-24s", mark, p.Name)
		if i == m.sel {
			nameLine = styleSel.Render(fmt.Sprintf(">%-29s", mark+" "+p.Name))
		} else if m.hover == id {
			nameLine = styleHover.Render(fmt.Sprintf("%s %-24s", mark, p.Name))
		}
		sub := styleDim.Render(fmt.Sprintf("   %s  seen %s", shortAddr(p.Addr), ago(p.LastSeen)))
		if m.hover == id && m.sel != i {
			sub = styleHover.Render(fmt.Sprintf("   %s  seen %s", shortAddr(p.Addr), ago(p.LastSeen)))
		}
		lines = append(lines, nameLine, sub)
		m.regions = append(m.regions, region{id: id, x: x0, y: y0 + 1 + 2*i, w: w, h: 2})
	}
	for len(lines) < h {
		lines = append(lines, "")
	}
	// Keep every line within the pane width so the detail pane's x offset
	// (and therefore the recorded hit regions) stays aligned.
	for i, l := range lines[:h] {
		if lipgloss.Width(l) > w {
			lines[i] = ansi.Truncate(l, w, "…")
		}
	}
	return strings.Join(lines[:h], "\n")
}

// btn is one clickable button on a button row.
type btn struct {
	id    string
	label string
	hot   bool // highlighted (primary) action
}

// buttonStyle picks the style for a button, accounting for hover and hot.
func (m Model) buttonStyle(b btn) lipgloss.Style {
	if b.hot {
		if m.hover == b.id {
			return styleBtnSelHover
		}
		return styleBtnSel
	}
	if m.hover == b.id {
		return styleBtnHover
	}
	return styleBtn
}

// buttonRow renders a wrapping row of buttons into b starting at absolute
// screen row y, pane origin x, and returns the next free row. Regions are
// recorded from the rendered widths, so clicks always land. Buttons are
// single-line (no borders); if a style ever renders multi-line, the region
// covers the full block and the row advances by its real height.
func (m Model) buttonRow(b *strings.Builder, btns []btn, x0, y, w int) int {
	row := ""
	rowX := x0
	rowY := y
	flush := func() {
		if row != "" {
			b.WriteString(row + "\n")
			row = ""
		}
	}
	for _, bt := range btns {
		rendered := m.buttonStyle(bt).Render(bt.label)
		lines := strings.Split(rendered, "\n")
		bw := max(lipgloss.Width(lines[0]), lipgloss.Width(lines[len(lines)-1]))
		if row != "" && rowX+1+bw > x0+w {
			flush()
			rowY++
			rowX = x0
		}
		row += rendered + " "
		m.regions = append(m.regions, region{id: bt.id, x: rowX, y: rowY, w: bw, h: len(lines)})
		rowX += bw + 1
	}
	flush()
	return rowY + 1
}

func (m Model) renderDetail(w, h, x0, y0 int) string {
	var b strings.Builder
	b.WriteString(stylePaneHdr.Render(" DEVICE ") + "\n")
	y := y0 + 1 // next free absolute row

	if !m.snap.connected {
		if info, ok := m.selected(); ok {
			b.WriteString(styleTitle.Render(info.Name) + "\n")
			y++
			b.WriteString(fmt.Sprintf("addr %s\n", info.Addr))
			y++
			if info.Serial != "" {
				b.WriteString(fmt.Sprintf("serial %s\n", info.Serial))
				y++
			}
			if m.hasDesired {
				b.WriteString(m.renderDesired())
				y += 1 + len(m.desired.Schedules)
			}
			b.WriteString("\n")
			y++
			y = m.buttonRow(&b, []btn{{id: "btn-connect", label: " connect "}}, x0, y, w)
			b.WriteString("(or press c)\n")
		} else {
			b.WriteString("no plugs known yet — waiting for the first scan\n")
		}
		return clip(b.String(), w, h)
	}

	// Connected: state summary.
	state := styleOff.Render("off")
	if m.snap.on {
		state = styleOn.Render(fmt.Sprintf("on @ %d%%", m.snap.brightness))
	}
	mode := "appliance"
	if m.snap.mode == zuli.ModeDimmable {
		mode = "dimmable"
	}
	b.WriteString(fmt.Sprintf("%s  %s  mode=%s\n", styleTitle.Render(m.snap.name), state, mode))
	y++
	if m.snap.version != "" {
		b.WriteString(styleDim.Render("firmware "+m.snap.version) + "\n")
		y++
	}
	if m.snap.power != nil {
		b.WriteString(styleDim.Render(fmt.Sprintf("power %d mA, %d mW, pf=%.2f",
			m.snap.power.CurrentMA, m.snap.power.PowerMW, float64(m.snap.power.PFMilli)/1000)) + "\n")
		y++
	}
	if m.snap.serial != "" {
		b.WriteString(styleDim.Render("serial "+m.snap.serial) + "\n")
		y++
	}
	b.WriteString("\n")
	y++

	// Buttons row (wraps as needed).
	y = m.buttonRow(&b, []btn{
		{id: "btn-on", label: " on "},
		{id: "btn-off", label: " off "},
		{id: "btn-refresh", label: " refresh "},
		{id: "btn-sync", label: " sync ", hot: true},
		{id: "btn-schedules", label: " schedules "},
		{id: "btn-rename", label: " rename "},
		{id: "btn-disconnect", label: " disconnect "},
	}, x0, y, w)
	b.WriteString("\n")
	y++

	// Brightness bar (click to set).
	bar, barLabelW, barW := renderBar(m.desired.Brightness, min(30, max(w-lipgloss.Width("brightness 100%  "), 8)))
	b.WriteString(bar + "\n")
	m.regions = append(m.regions, region{id: "bright", x: x0 + barLabelW, y: y, w: barW, h: 1})
	y++

	// Desired state schedules.
	if m.hasDesired {
		b.WriteString(stylePaneHdr.Render(" desired ") + "\n")
		y++
		for i, s := range m.desired.Schedules {
			en := ""
			if !s.Enabled {
				en = styleDim.Render(" (disabled)")
			}
			b.WriteString(fmt.Sprintf(" %d. %-3s %02d:%02d %s%s\n",
				i, s.Action, s.Hour, s.Minute, daysLabel(s.Weekdays), en))
			y++
		}
		b.WriteString(styleDim.Render(" add <on|off> HH:MM <days> · del <n> · sync\n"))
		y++
	} else {
		b.WriteString(styleDim.Render(" no stored desired state — type 'init' to create one\n"))
		y++
	}

	// Device schedules.
	if len(m.snap.schedules) > 0 {
		b.WriteString(stylePaneHdr.Render(" on device ") + "\n")
		y++
		for _, r := range m.snap.schedules {
			en := "on "
			if !r.Enabled {
				en = "off"
			}
			b.WriteString(fmt.Sprintf("    %s %02d:%02d:%02d %s %s\n",
				actionName(r.Action), r.Hour, r.Minute, r.Second,
				weekdayLabel(r.Weekdays), en))
			y++
		}
	}

	if m.renaming {
		b.WriteString("\n" + m.rename.View() + "\n")
	}
	return clip(b.String(), w, h)
}

func (m Model) renderDesired() string {
	if !m.hasDesired {
		return ""
	}
	var b strings.Builder
	b.WriteString(stylePaneHdr.Render(" desired ") + "\n")
	for i, s := range m.desired.Schedules {
		b.WriteString(fmt.Sprintf(" %d. %-3s %02d:%02d %s\n", i, s.Action, s.Hour, s.Minute, daysLabel(s.Weekdays)))
	}
	return b.String()
}

func (m Model) renderLog(w, h int) string {
	start := max(0, len(m.logs)-(h-1))
	lines := []string{stylePaneHdr.Render(" LOG ")}
	for _, l := range m.logs[start:] {
		lines = append(lines, styleLog.Render(l))
	}
	for len(lines) < h {
		lines = append(lines, "")
	}
	return strings.Join(lines[:h], "\n")
}

func (m Model) renderHelp(w, h int) string {
	body := strings.Join([]string{
		styleTitle.Render(" zuli TUI help ") + "  (click or press esc to close)",
		"",
		"  j/k, ↑/↓, wheel   select plug (click a row too)",
		"  c / click         connect to selected plug",
		"  double-click      connect to the clicked plug",
		"  x / click         disconnect",
		"  o / f / t         on · off · toggle (click buttons too)",
		"  +/-               brightness ±10 (persisted; click bar to set)",
		"  r / click         refresh state, power, firmware",
		"  g / click         list schedules stored on the device",
		"  S / click         sync device from stored desired state",
		"  n / click         rename selected plug",
		"",
		"  command line (press i, or click it to focus; esc blurs):",
		"    on [0-100] · off · sync · refresh · schedules",
		"    add off 22:30 daily   (or: weekdays, weekend, mon,tue…)",
		"    del <n> · show · init · rename <name>",
		"",
		"  Schedule edits are saved to the desired state immediately;",
		"  press sync to push them to the plug.",
		"",
		"  q / ctrl+c        quit",
	}, "\n")
	box := lipgloss.NewStyle().
		Border(lipgloss.RoundedBorder()).
		Padding(1, 3).
		Background(lipgloss.Color("235")).
		Render(body)
	m.regions = append(m.regions, region{id: "body", x: 0, y: 0, w: w, h: h})
	return lipgloss.Place(w, h, lipgloss.Center, lipgloss.Center, box)
}

// renderBar draws a horizontal brightness bar. It returns the rendered
// line, the label's width and the bar's width; the clickable region is
// [labelWidth, labelWidth+barWidth) on that line.
func renderBar(pct, width int) (string, int, int) {
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	filled := pct * width / 100
	bar := styleOn.Render(strings.Repeat("█", filled)) +
		styleDim.Render(strings.Repeat("░", width-filled))
	label := fmt.Sprintf("brightness %3d%%  ", pct)
	return label + bar, lipgloss.Width(label), width
}

// clip truncates rendered text to w columns and h rows.
func clip(s string, w, h int) string {
	lines := strings.Split(s, "\n")
	if len(lines) > h {
		lines = lines[:h]
	}
	for i, l := range lines {
		if lipgloss.Width(l) > w {
			lines[i] = ansi.Truncate(l, w, "…")
		}
	}
	return strings.Join(lines, "\n")
}

// --- small helpers ---------------------------------------------------------

func shortAddr(a string) string {
	if len(a) > 8 {
		return a[:8] + "…"
	}
	return a
}

func orNone(s string) string {
	if s == "" {
		return "(unknown)"
	}
	return s
}

func ago(t time.Time) string {
	if t.IsZero() {
		return "never"
	}
	d := time.Since(t)
	switch {
	case d < time.Minute:
		return fmt.Sprintf("%ds ago", int(d.Seconds()))
	case d < time.Hour:
		return fmt.Sprintf("%dm ago", int(d.Minutes()))
	default:
		return fmt.Sprintf("%dh ago", int(d.Hours()))
	}
}

func actionName(a byte) string {
	if a == zuli.ActionOff {
		return "off"
	}
	return "on "
}

func daysLabel(wd [7]bool) string {
	names := []string{"mon", "tue", "wed", "thu", "fri", "sat", "sun"}
	all := true
	for _, v := range wd {
		if !v {
			all = false
			break
		}
	}
	if all {
		return "daily"
	}
	var out []string
	for i, v := range wd {
		if v {
			out = append(out, names[i])
		}
	}
	return strings.Join(out, ",")
}

// weekdayLabel converts a Sunday-first wire bitmask to Mon-first labels.
func weekdayLabel(bits byte) string {
	names := []string{"sun", "mon", "tue", "wed", "thu", "fri", "sat"}
	var out []string
	for i := 0; i < 7; i++ {
		if bits&(1<<i) != 0 {
			out = append(out, names[i])
		}
	}
	return strings.Join(out, ",")
}

func describeSync(r zuli.SyncReport) string {
	parts := []string{}
	if len(r.SchedulesAdded) > 0 {
		parts = append(parts, fmt.Sprintf("+%d schedules", len(r.SchedulesAdded)))
	}
	if len(r.SchedulesRemoved) > 0 {
		parts = append(parts, fmt.Sprintf("-%d schedules", len(r.SchedulesRemoved)))
	}
	if r.ClockSet {
		parts = append(parts, "clock set")
	}
	if r.BrightnessSet >= 0 {
		parts = append(parts, fmt.Sprintf("brightness=%d", r.BrightnessSet))
	}
	if len(parts) == 0 {
		return "no changes needed"
	}
	return strings.Join(parts, ", ")
}

func describeState(st zuli.DesiredState) string {
	parts := []string{fmt.Sprintf("brightness=%d", st.Brightness)}
	for _, s := range st.Schedules {
		parts = append(parts, fmt.Sprintf("%s %02d:%02d %s", s.Action, s.Hour, s.Minute, daysLabel(s.Weekdays)))
	}
	return strings.Join(parts, " · ")
}
