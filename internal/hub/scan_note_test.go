package hub

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestNoteScanResult(t *testing.T) {
	h := &Hub{}
	ctx := context.Background()

	h.noteScanResult(ctx, errors.New("zuli: bluetooth init: can't create socket: operation not permitted"))
	if !strings.HasPrefix(h.autoNote, "Bluetooth unavailable:") || !strings.Contains(h.autoNote, "CAP_NET_RAW") {
		t.Fatalf("note after failure = %q", h.autoNote)
	}

	h.noteScanResult(ctx, nil)
	if h.autoNote != "" || h.scanErr != "" {
		t.Fatalf("after recovery note=%q err=%q", h.autoNote, h.scanErr)
	}

	// A note set by the supervisor meanwhile is left alone on recovery.
	h.noteScanResult(ctx, errors.New("boom"))
	h.autoNote = "auto-connecting to lamp…"
	h.noteScanResult(ctx, nil)
	if h.autoNote != "auto-connecting to lamp…" {
		t.Fatalf("supervisor note clobbered: %q", h.autoNote)
	}

	// Shutdown is not an error.
	cctx, cancel := context.WithCancel(ctx)
	cancel()
	h.noteScanResult(cctx, errors.New("closed"))
	if h.scanErr != "" {
		t.Fatalf("cancelled scan recorded %q", h.scanErr)
	}
}
