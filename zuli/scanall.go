// Multi-device scanning: collect every Zuli plug visible in a scan window.
package zuli

import (
	"context"
	"fmt"
	"sort"
	"time"

	"github.com/go-ble/ble"
)

// ScannedDevice is one unique plug seen during a scan window.
type ScannedDevice struct {
	Addr   string     // platform address (CoreBluetooth UUID on macOS, MAC on Linux)
	Advert AdvertData // latest advertisement for this address
}

// ScanAll scans for Zuli Smartplugs for the window length in opts and
// returns every unique address seen, strongest signal first. Unlike Scan it
// does not treat "nothing found" as an error — the result is simply empty —
// because the TUI scans repeatedly and a quiet window is normal.
//
// The plug only advertises while disconnected, so a single window may miss
// one that is currently connected elsewhere.
func ScanAll(ctx context.Context, opts *ScanOptions) ([]ScannedDevice, error) {
	if opts == nil || opts.Timeout == 0 {
		opts = &ScanOptions{Timeout: 5 * time.Second}
	}
	d, err := newDevice()
	if err != nil {
		return nil, fmt.Errorf("zuli: bluetooth init: %w", err)
	}
	ble.SetDefaultDevice(d)
	sctx, cancel := context.WithTimeout(ctx, opts.Timeout)
	defer cancel()

	byAddr := make(map[string]ScannedDevice)
	done := make(chan struct{})
	go func() {
		_ = ble.Scan(sctx, false, func(a ble.Advertisement) {
			if !isZuli(a) {
				return
			}
			addr := a.Addr().String()
			byAddr[addr] = ScannedDevice{Addr: addr, Advert: DecodeAdvertisement(a)}
		}, nil)
		close(done)
	}()
	select {
	case <-done:
	case <-sctx.Done():
		// Window elapsed (or ctx cancelled): return what we saw.
		<-done
	}

	out := make([]ScannedDevice, 0, len(byAddr))
	for _, sd := range byAddr {
		out = append(out, sd)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Advert.RSSI > out[j].Advert.RSSI })
	return out, nil
}
