// Command zulictl is a smoke-test CLI for the zuli Go client.
//
// Usage:
//
//	zulictl            # scan, connect, version, read, on 100, power, off
//	zulictl scan       # scan only
//	zulictl status     # connect, read state + power + mode
//	zulictl on [0-100] # turn on (default 100)
//	zulictl off        # turn off
//	zulictl shell      # interactive REPL: connect once, run commands, auto-reconnect
//	zulictl init       # store the default desired state for this plug
//	zulictl sync       # connect and repair schedules/clock/brightness
//	zulictl show       # print the stored desired state for this plug
//
// The desired state directory defaults to <user config dir>/zuli-go and can
// be overridden with the ZULI_STATE_DIR environment variable.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/lsanwick/zuli-go/zuli"
)

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	args := os.Args[1:]
	cmdName := "smoke"
	if len(args) > 0 {
		cmdName = args[0]
		args = args[1:]
	}

	switch cmdName {
	case "scan":
		runScan(ctx)
	case "status":
		runStatus(ctx)
	case "on":
		brightness := 100
		if len(args) > 0 {
			b, err := strconv.Atoi(args[0])
			if err != nil {
				fatal("bad brightness: %v", err)
			}
			brightness = b
		}
		runSimple(ctx, func(z *zuli.Device) error { return z.On(ctx, brightness) })
	case "off":
		runSimple(ctx, func(z *zuli.Device) error { return z.Off(ctx) })
	case "shell":
		runShell()
	case "init":
		runInit(ctx, len(args) > 0 && args[0] == "--force")
	case "sync":
		runSync(ctx)
	case "show":
		runShow(ctx)
	case "smoke":
		runSmoke(ctx)
	default:
		fatal("unknown command %q", cmdName)
	}
}

func fatal(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "error: "+format+"\n", a...)
	os.Exit(1)
}

func connect(ctx context.Context) *zuli.Device {
	z, err := zuli.Connect(ctx, nil)
	if err != nil {
		fatal("%v", err)
	}
	return z
}

func runScan(ctx context.Context) {
	adv, err := zuli.Scan(ctx, nil)
	if err != nil {
		fatal("%v", err)
	}
	d := zuli.DecodeAdvertisement(adv)
	fmt.Printf("found %s at %s rssi=%d\n", d.Name, adv.Addr(), d.RSSI)
	if d.Available {
		fmt.Printf("  brightness=%d raw=% x\n", d.Brightness, d.Raw)
	} else {
		fmt.Printf("  no mfg data (raw=% x)\n", d.Raw)
	}
}

func printStatus(ctx context.Context, z *zuli.Device) error {
	on, brightness, err := z.Read(ctx)
	if err != nil {
		return fmt.Errorf("read: %w", err)
	}
	mode, err := z.Mode(ctx)
	if err != nil {
		return fmt.Errorf("mode: %w", err)
	}
	modeName := "?"
	if mode == zuli.ModeAppliance {
		modeName = "appliance"
	} else if mode == zuli.ModeDimmable {
		modeName = "dimmable"
	}
	fmt.Printf("state: on=%v brightness=%d mode=%s\n", on, brightness, modeName)
	return nil
}

func printPower(ctx context.Context, z *zuli.Device) error {
	p, err := z.Power(ctx)
	if err != nil {
		return fmt.Errorf("power: %w", err)
	}
	fmt.Printf("power: %d mA, %d mW, pf=%.3f\n", p.CurrentMA, p.PowerMW, float64(p.PFMilli)/1000)
	return nil
}

func runStatus(ctx context.Context) {
	z := connect(ctx)
	defer z.Disconnect()
	if err := printStatus(ctx, z); err != nil {
		fatal("%v", err)
	}
	if err := printPower(ctx, z); err != nil {
		fatal("%v", err)
	}
}

func runSimple(ctx context.Context, fn func(*zuli.Device) error) {
	z := connect(ctx)
	defer z.Disconnect()
	if err := fn(z); err != nil {
		fatal("%v", err)
	}
}

func openStore() *zuli.FileStore {
	dir := os.Getenv("ZULI_STATE_DIR")
	if dir == "" {
		base, err := os.UserConfigDir()
		if err != nil {
			fatal("state dir: %v (set ZULI_STATE_DIR)", err)
		}
		dir = filepath.Join(base, "zuli-go")
	}
	fs, err := zuli.NewFileStore(dir)
	if err != nil {
		fatal("%v", err)
	}
	return fs
}

func initState(ctx context.Context, z *zuli.Device, force bool) error {
	serial, err := z.Serial(ctx)
	if err != nil {
		return fmt.Errorf("serial: %w", err)
	}
	fs := openStore()
	if !force {
		if _, err := fs.Load(serial); err == nil {
			return fmt.Errorf("state for %s already exists (use --force to overwrite)", serial)
		}
	}
	st := zuli.DefaultState()
	if err := fs.Save(serial, st); err != nil {
		return fmt.Errorf("save: %w", err)
	}
	fmt.Printf("stored default state for %s\n", serial)
	printState(st)
	return nil
}

func runInit(ctx context.Context, force bool) {
	z := connect(ctx)
	defer z.Disconnect()
	if err := initState(ctx, z, force); err != nil {
		fatal("%v", err)
	}
}

func syncOnce(ctx context.Context, z *zuli.Device) error {
	serial, err := z.Serial(ctx)
	if err != nil {
		return fmt.Errorf("serial: %w", err)
	}
	fs := openStore()
	desired, err := fs.Load(serial)
	if err != nil {
		return fmt.Errorf("no stored state for %s — run `init` first: %w", serial, err)
	}
	rep, err := (&zuli.Syncer{}).Sync(ctx, z, desired)
	if err != nil {
		return fmt.Errorf("sync: %w", err)
	}
	if rep.Empty() {
		fmt.Println("device already matches desired state")
	} else {
		for _, k := range rep.SchedulesAdded {
			fmt.Printf("added schedule %s\n", k)
		}
		for _, k := range rep.SchedulesRemoved {
			fmt.Printf("removed schedule %s\n", k)
		}
		if rep.ClockSet {
			fmt.Println("clock set to local time")
		}
		if rep.BrightnessSet >= 0 {
			fmt.Printf("brightness set to %d\n", rep.BrightnessSet)
		}
	}
	return nil
}

func runSync(ctx context.Context) {
	z := connect(ctx)
	defer z.Disconnect()
	if err := syncOnce(ctx, z); err != nil {
		fatal("%v", err)
	}
}

func showState(ctx context.Context, z *zuli.Device) error {
	serial, err := z.Serial(ctx)
	if err != nil {
		return fmt.Errorf("serial: %w", err)
	}
	fs := openStore()
	st, err := fs.Load(serial)
	if err != nil {
		return fmt.Errorf("no stored state for %s: %w", serial, err)
	}
	fmt.Printf("serial: %s\n", serial)
	printState(st)
	return nil
}

func runShow(ctx context.Context) {
	z := connect(ctx)
	defer z.Disconnect()
	if err := showState(ctx, z); err != nil {
		fatal("%v", err)
	}
}

func printState(st zuli.DesiredState) {
	enc, _ := json.MarshalIndent(st, "  ", "  ")
	fmt.Printf("  %s\n", enc)
}

func runSmoke(ctx context.Context) {
	z := connect(ctx)
	defer z.Disconnect()
	fmt.Println("connected")

	ver, err := z.Version(ctx)
	if err != nil {
		fatal("version: %v", err)
	}
	fmt.Printf("version: %q\n", ver)

	on, brightness, err := z.Read(ctx)
	if err != nil {
		fatal("read: %v", err)
	}
	fmt.Printf("state: on=%v brightness=%d\n", on, brightness)

	if err := z.On(ctx, 100); err != nil {
		fatal("on: %v", err)
	}
	fmt.Println("on @100 ok")
	time.Sleep(500 * time.Millisecond)

	p, err := z.Power(ctx)
	if err != nil {
		fatal("power: %v", err)
	}
	fmt.Printf("power: %d mA, %d mW, pf=%.3f\n", p.CurrentMA, p.PowerMW, float64(p.PFMilli)/1000)

	on, brightness, err = z.Read(ctx)
	if err != nil {
		fatal("read: %v", err)
	}
	fmt.Printf("state after on: on=%v brightness=%d\n", on, brightness)

	if err := z.Off(ctx); err != nil {
		fatal("off: %v", err)
	}
	fmt.Println("off ok")

	// The plug takes a moment to update the 0x14 state read after OFF.
	time.Sleep(1 * time.Second)

	on, _, err = z.Read(ctx)
	if err != nil {
		fatal("read: %v", err)
	}
	fmt.Printf("final state: on=%v\n", on)
	fmt.Println("smoke test passed")
}

// runShell is an interactive REPL: it keeps scanning for the plug in the
// background until connected, then serves commands until the link drops or
// the user quits. While connected the plug stops advertising, so scanning
// only runs while disconnected.
//
// Stdin is read on a separate goroutine so the loop can react to a
// background connection as soon as it happens (instead of only when the
// user presses Enter). Commands issued while disconnected are queued and
// run automatically once the device is found.
func runShell() {
	in := bufio.NewReader(os.Stdin)
	fmt.Println("zuli shell — scanning for the plug in the background; type 'help' for commands, Ctrl-D to quit")

	var dev *zuli.Device

	var errMu sync.Mutex
	var lastScanErr error
	setScanErr := func(err error) {
		errMu.Lock()
		lastScanErr = err
		errMu.Unlock()
	}
	getScanErr := func() error {
		errMu.Lock()
		defer errMu.Unlock()
		return lastScanErr
	}

	// startScan runs a goroutine that retries scan+connect every few
	// seconds until it succeeds, then delivers the device on a fresh
	// channel (stale goroutines from earlier attempts write to old
	// channels nobody reads).
	startScan := func() chan *zuli.Device {
		ch := make(chan *zuli.Device, 1)
		go func() {
			for {
				cctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
				d, err := zuli.Connect(cctx, nil)
				cancel()
				if err == nil {
					ch <- d
					return
				}
				setScanErr(err)
				time.Sleep(2 * time.Second)
			}
		}()
		return ch
	}

	// readLines forwards stdin lines to a channel so the main loop can
	// select on both input and connection events.
	lines := make(chan string, 64)
	go func() {
		for {
			line, err := in.ReadString('\n')
			if err != nil { // EOF (Ctrl-D)
				close(lines)
				return
			}
			lines <- line
		}
	}()

	// runCmd executes one device command with a timeout and handles
	// link-loss by dropping the device and rescanning.
	runCmd := func(fields []string) {
		cctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		err := shellCommand(cctx, dev, fields)
		cancel()
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			if isLinkError(err) {
				fmt.Println("[link lost — disconnecting and rescanning]")
				dev.Disconnect()
				dev = nil
				startScan()
			}
		}
	}

	var pending []string // command queued while disconnected; runs on connect
	currentCh := startScan()
	for {
		select {
		case d := <-currentCh:
			dev = d
			fmt.Println("connected")
			if pending != nil {
				fields := pending
				pending = nil
				runCmd(fields)
			}
		case line, ok := <-lines:
			if !ok { // stdin closed
				if dev != nil {
					dev.Disconnect()
				}
				return
			}
			fields := strings.Fields(line)
			if len(fields) == 0 {
				continue
			}
			fmt.Printf("zuli> %s\n", strings.Join(fields, " "))

			switch fields[0] {
			case "quit", "exit", "q":
				if dev != nil {
					dev.Disconnect()
				}
				return
			case "help":
				fmt.Println(`commands:
  status            on/off, brightness, mode
  power             current draw (mA, mW, pf)
  read              on/off + brightness
  version           firmware version
  on [0-100]        turn on (default 100)
  off               turn off
  schedules         list schedules stored on the device
  clock             device clock
  sync              repair device from stored desired state
  init [--force]    store default desired state for this plug
  show              print stored desired state
  reconnect         drop the link and scan again
  quit              disconnect and exit`)
			case "reconnect":
				if dev != nil {
					dev.Disconnect()
				}
				dev = nil
				pending = nil
				currentCh = startScan()
				fmt.Println("dropped link, rescanning…")
			default:
				if dev == nil {
					pending = fields
					fmt.Println("not connected — command queued; it will run when the plug is found")
					if e := getScanErr(); e != nil {
						fmt.Printf("last scan/connect error: %v\n", e)
					}
					continue
				}
				runCmd(fields)
			}
		}
	}
}

// shellCommand executes one REPL command against a connected device.
func shellCommand(ctx context.Context, z *zuli.Device, fields []string) error {
	switch fields[0] {
	case "status":
		return printStatus(ctx, z)
	case "power":
		return printPower(ctx, z)
	case "read":
		on, brightness, err := z.Read(ctx)
		if err != nil {
			return err
		}
		fmt.Printf("on=%v brightness=%d\n", on, brightness)
		return nil
	case "version":
		v, err := z.Version(ctx)
		if err != nil {
			return err
		}
		fmt.Printf("version: %q\n", v)
		return nil
	case "on":
		brightness := 100
		if len(fields) > 1 {
			b, err := strconv.Atoi(fields[1])
			if err != nil {
				return fmt.Errorf("bad brightness: %w", err)
			}
			brightness = b
		}
		if err := z.On(ctx, brightness); err != nil {
			return err
		}
		fmt.Printf("on @%d ok\n", brightness)
		return nil
	case "off":
		if err := z.Off(ctx); err != nil {
			return err
		}
		fmt.Println("off ok")
		return nil
	case "schedules":
		recs, err := z.Schedules(ctx)
		if err != nil {
			return err
		}
		if len(recs) == 0 {
			fmt.Println("no schedules stored")
			return nil
		}
		for i, r := range recs {
			act := "ON "
			if r.Action == zuli.ActionOff {
				act = "OFF"
			}
			state := "disabled"
			if r.Enabled {
				state = "enabled"
			}
			fmt.Printf("%d: %s %02d:%02d:%02d days=%#08b %s\n",
				i+1, act, r.Hour, r.Minute, r.Second, r.Weekdays, state)
		}
		return nil
	case "clock":
		c, err := z.Clock(ctx)
		if err != nil {
			return err
		}
		fmt.Printf("device clock: %s\n", c.Time().Format("2006-01-02 15:04:05"))
		return nil
	case "sync":
		return syncOnce(ctx, z)
	case "init":
		return initState(ctx, z, len(fields) > 1 && fields[1] == "--force")
	case "show":
		return showState(ctx, z)
	default:
		return fmt.Errorf("unknown command %q — type 'help'", fields[0])
	}
}

// isLinkError reports whether err looks like a broken BLE link (as opposed
// to a protocol-level rejection such as BAD_LENGTH), meaning the next
// command should rescan and reconnect.
func isLinkError(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	for _, s := range []string{"write", "read:", "connect", "discover", "deadline exceeded", "connection"} {
		if strings.Contains(msg, s) {
			return true
		}
	}
	return false
}
