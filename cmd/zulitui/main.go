// zulitui: a fullscreen terminal UI for managing Zuli smart plugs.
//
// Scans for plugs in the background, gives each a random friendly name
// (editable), and lets you connect and control the selected plug with the
// keyboard or mouse. Schedule and name edits persist immediately to the
// desired-state store and can be pushed to the plug with "sync".
package main

import (
	"fmt"
	"os"
	"path/filepath"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/lsanwick/zuli-go/zuli"
)

func main() {
	dir, err := resolveDir()
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
	reg, err := zuli.OpenRegistry(dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
	store, err := zuli.NewFileStore(dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}

	m := newModel(reg, store)
	m.log("registry: %s", reg.Path())
	p := tea.NewProgram(m, tea.WithMouseCellMotion(), tea.WithAltScreen())
	if _, err := p.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}

func resolveDir() (string, error) {
	if dir := os.Getenv("ZULI_STATE_DIR"); dir != "" {
		return dir, nil
	}
	base, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("state dir: %w (set ZULI_STATE_DIR)", err)
	}
	return filepath.Join(base, "zuli-go"), nil
}
