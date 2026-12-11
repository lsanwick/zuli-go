# zuli-go

Go library and tools for controlling [Zuli](https://zuli.com) smart plugs over
Bluetooth Low Energy, plus an HTTP server with a web UI.

## What's here

- **`zuli/` package** — BLE discovery, connection, and control
  of Zuli plugs: read/write power and brightness, schedules, brightness
  config, and a plug clock. `DiscoverProfile` figures out which characteristics
  the plug exposes; protocol encoding is covered by tests without hardware.
  The protocol itself is documented in the
  [wiki](https://github.com/lsanwick/zuli-go/wiki/BLE%E2%80%90Protocol).
- **`internal/hub`** — a live supervisor: background scanning, auto-connect to
  known plugs, config sync, periodic telemetry refresh, and SSE fan-out of the
  full state document.
- **`cmd/zuliserver`** — single-binary HTTP server: REST API (OpenAPI 3.0 at
  `/api/openapi.yaml`), SSE at `/api/events`, and the embedded React UI served
  on one port. Defaults to `:8737`.
- **`cmd/zulictl`** — CLI for connect/disconnect, power, schedules, sync.
- **`cmd/zuliscan`** — advertising scanner / debug helper.
- **`cmd/zulitui`** — terminal UI for hands-on control.
- **`cmd/advdebug`** — macOS-only helper: prints every BLE advertisement.
- **`probe/`** — the Python/bleak scripts used to reverse-engineer the
  protocol (see [`probe/README.md`](probe/README.md)).
- **`web/`** — React + Vite + TypeScript + Tailwind 4 + Mantine frontend
  (mobile-first; embedded into `zuliserver` via `go:embed`).

## Build

```sh
# server with embedded UI
cd web && pnpm install && pnpm build:go
cd .. && go build -o zuliserver ./cmd/zuliserver

# or just the CLIs
go build ./cmd/...
```

## Run

```sh
./zuliserver                 # http://localhost:8737
```

The UI lists discovered plugs with a power switch and signal bars, manages
groups (shared schedules pushed to members), and shows per-plug desired config
with a divergence-aware save & sync. The server reconnects and keeps state
live automatically; manual operations turn auto mode off.

## Hardware notes

- Only one BLE connection at a time — don't run multiple Zuli clients
  concurrently.
- Plugs advertise only while disconnected; the hub handles connect/disconnect
  sequencing.

## API

The REST contract lives in [`api/openapi.yaml`](api/openapi.yaml).

## License

MIT. Protocol notes: [wiki](https://github.com/lsanwick/zuli-go/wiki/BLE%E2%80%90Protocol).
