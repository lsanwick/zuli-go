// Device worker: owns the BLE connection and serializes every device
// operation. The TUI never touches a *zuli.Device directly — it dispatches
// ops here and receives replies as Bubble Tea messages.
package main

import (
	"context"
	"fmt"
	"sync"
	"time"

	"github.com/charmbracelet/bubbletea"
	"github.com/lsanwick/zuli-go/zuli"
)

type snap struct {
	connected  bool
	key        string // registry key (serial once known, else addr)
	name       string
	serial     string
	on         bool
	brightness int
	mode       byte
	version    string
	schedules  []zuli.ScheduleRecord
	power      *zuli.Power
	lastSync   *zuli.SyncReport
	lastErr    string
}

type devOp struct {
	kind string
	fn   func(ctx context.Context, w *worker) error
	resp chan devReply
}

type devReply struct {
	kind string
	err  error
}

type worker struct {
	mu  sync.Mutex
	ops chan *devOp
	reg *zuli.Registry

	dev *zuli.Device
	st  snap
}

func newWorker(reg *zuli.Registry) *worker {
	return &worker{reg: reg, ops: make(chan *devOp, 8)}
}

// run is the worker loop: one op at a time, each with a timeout.
func (w *worker) run() {
	for op := range w.ops {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		var err error
		if op.fn != nil {
			err = op.fn(ctx, w)
		}
		cancel()
		w.mu.Lock()
		if err != nil {
			w.st.lastErr = err.Error()
		} else {
			w.st.lastErr = ""
		}
		w.mu.Unlock()
		op.resp <- devReply{kind: op.kind, err: err}
	}
}

func (w *worker) snapshot() snap {
	w.mu.Lock()
	defer w.mu.Unlock()
	s := w.st
	s.schedules = append([]zuli.ScheduleRecord(nil), w.st.schedules...)
	return s
}

// dispatch queues an op and returns a Bubble Tea command that delivers the
// reply once the worker is done. kind names the op for logging.
func (w *worker) dispatch(kind string, fn func(ctx context.Context, w *worker) error) func() tea.Msg {
	op := &devOp{kind: kind, fn: fn, resp: make(chan devReply, 1)}
	select {
	case w.ops <- op:
	default:
		// Worker is backed up; report busy instead of blocking the UI.
		return func() tea.Msg { return opDoneMsg{kind: kind, err: fmt.Errorf("worker busy")} }
	}
	return func() tea.Msg {
		r := <-op.resp
		return opDoneMsg{kind: r.kind, err: r.err}
	}
}

// --- op implementations -------------------------------------------------

func (w *worker) snapshotInto(ctx context.Context) error {
	w.mu.Lock()
	dev := w.dev
	w.mu.Unlock()
	if dev == nil {
		return nil
	}
	on, b, err := dev.Read(ctx)
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	mode, err := dev.Mode(ctx)
	if err != nil {
		return fmt.Errorf("mode: %w", err)
	}
	w.mu.Lock()
	w.st.on, w.st.brightness, w.st.mode = on, b, mode
	w.mu.Unlock()
	return nil
}

func (w *worker) opConnect(key string) func() tea.Msg {
	return w.dispatch("connect", func(ctx context.Context, wk *worker) error {
		info, ok := wk.reg.Find(key)
		if !ok {
			return fmt.Errorf("plug %q not in registry", key)
		}
		dev, err := zuli.Connect(ctx, &zuli.ScanOptions{Timeout: 20 * time.Second})
		if err != nil {
			return err
		}
		serial, serr := dev.Serial(ctx)
		if serr == nil && serial != "" {
			if _, aerr := wk.reg.Attach(info.Addr, serial); aerr != nil {
				serial = "" // keep going; attachment is best-effort
			}
		}
		key := info.Addr
		if serial != "" {
			key = serial
		}
		wk.mu.Lock()
		wk.dev = dev
		wk.st = snap{
			connected: true,
			key:       key,
			name:      info.Name,
			serial:    serial,
		}
		wk.mu.Unlock()
		// Read initial state right away so the UI has something to show.
		return wk.snapshotInto(ctx)
	})
}

func (w *worker) opDisconnect() func() tea.Msg {
	return w.dispatch("disconnect", func(ctx context.Context, wk *worker) error {
		wk.mu.Lock()
		dev := wk.dev
		wk.dev = nil
		wk.st = snap{}
		wk.mu.Unlock()
		if dev == nil {
			return nil
		}
		return dev.Disconnect()
	})
}

func (w *worker) opOn(brightness int) func() tea.Msg {
	return w.dispatch("on", func(ctx context.Context, wk *worker) error {
		dev := wk.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		if err := dev.On(ctx, brightness); err != nil {
			return err
		}
		return wk.snapshotInto(ctx)
	})
}

func (w *worker) opOff() func() tea.Msg {
	return w.dispatch("off", func(ctx context.Context, wk *worker) error {
		dev := wk.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		if err := dev.Off(ctx); err != nil {
			return err
		}
		return wk.snapshotInto(ctx)
	})
}

func (w *worker) opRefresh() func() tea.Msg {
	return w.dispatch("refresh", func(ctx context.Context, wk *worker) error {
		dev := wk.current()
		if dev == nil {
			return nil
		}
		if err := wk.snapshotInto(ctx); err != nil {
			return err
		}
		if v, err := dev.Version(ctx); err == nil {
			wk.mu.Lock()
			wk.st.version = v
			wk.mu.Unlock()
		}
		if p, err := dev.Power(ctx); err == nil {
			wk.mu.Lock()
			wk.st.power = &p
			wk.mu.Unlock()
		}
		return nil
	})
}

func (w *worker) opSchedules() func() tea.Msg {
	return w.dispatch("schedules", func(ctx context.Context, wk *worker) error {
		dev := wk.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		recs, err := dev.Schedules(ctx)
		if err != nil {
			return err
		}
		wk.mu.Lock()
		wk.st.schedules = recs
		wk.mu.Unlock()
		return nil
	})
}

func (w *worker) opSync(store *zuli.FileStore) func() tea.Msg {
	return w.dispatch("sync", func(ctx context.Context, wk *worker) error {
		dev := wk.current()
		if dev == nil {
			return fmt.Errorf("not connected")
		}
		wk.mu.Lock()
		serial := wk.st.serial
		wk.mu.Unlock()
		if serial == "" {
			return fmt.Errorf("no serial known; reconnect once to learn it")
		}
		desired, err := store.Load(serial)
		if err != nil {
			return fmt.Errorf("load desired state: %w", err)
		}
		report, err := zuli.Sync(ctx, dev, desired)
		if err != nil {
			return err
		}
		wk.mu.Lock()
		wk.st.lastSync = &report
		wk.mu.Unlock()
		return wk.snapshotInto(ctx)
	})
}

func (w *worker) current() *zuli.Device {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.dev
}
