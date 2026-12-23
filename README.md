# zuli-go

Go library and tools for controlling [Zuli](https://zuli.com) smart plugs over
Bluetooth Low Energy, plus an HTTP server with a web UI.

## Install on a Raspberry Pi

```sh
curl -fsSL https://raw.githubusercontent.com/lsanwick/zuli-go/main/install.sh | bash
```

The installer asks a few questions, shows what it will download, and then
sets everything up: the server and web app, starting at boot, the Bluetooth
radio, and Apple Home or Google Home if you want them. It works on
Raspberry Pi OS and other Debian-based systems with systemd (64-bit, or
32-bit on a Pi 2 or newer; older Pis need a prebuilt release).

- **Update or change your choices:** run it again. Plugs, schedules,
  pairings and server flags are kept. It also takes over a
  `zuliserver.service` that you set up by hand.
- **Without questions:** add `-s -- --yes` after `bash`. `-s -- --help`
  lists all options.
- **Uninstall:** add `-s -- --uninstall`. Your plugs, schedules and pairings
  are kept.

It uses a prebuilt [release](https://github.com/lsanwick/zuli-go/releases)
if there is one, and otherwise builds Zuli on the Pi, which is slower.
Pushing a `v*` tag publishes a release (`.github/workflows/release.yml`).

## What's here

- **`zuli/` package** — BLE discovery, connection, and control
  of Zuli plugs: read/write power and brightness, schedules, brightness
  config, and a plug clock. `DiscoverProfile` figures out which characteristics
  the plug exposes; protocol encoding is covered by tests without hardware.
  The protocol itself is documented in the
  [wiki](https://github.com/lsanwick/zuli-go/wiki/BLE-Protocol).
- **`internal/hub`** — a live supervisor: background scanning, auto-connect to
  known plugs, config sync, periodic telemetry refresh, and SSE fan-out of the
  full state document.
- **`cmd/zuliserver`** — single-binary HTTP server: REST API (OpenAPI 3.0 at
  `/api/openapi.yaml`), SSE at `/api/events`, and the embedded React UI served
  on one port. Defaults to `:8737`. With `-homekit` it also publishes the
  plugs to Apple Home as a HomeKit bridge; see
  [`docs/home-assistant.md`](docs/home-assistant.md) for Apple Home and
  Home Assistant setup.
- **`matter/`** — Matter bridge sidecar (Node.js, matter.js) that exposes
  the plugs to Google Home and other Matter controllers through
  `zuliserver`'s REST API; see [`docs/google-home.md`](docs/google-home.md).
- **`cmd/zulictl`** — CLI for connect/disconnect, power, schedules, sync.
- **`cmd/zuliscan`** — advertising scanner / debug helper.
- **`cmd/zulitui`** — terminal UI for hands-on control.
- **`cmd/advdebug`** — macOS-only helper: prints every BLE advertisement.
- **`probe/`** — the Python/bleak scripts used to reverse-engineer the
  protocol (see [`probe/README.md`](probe/README.md)).
- **`web/`** — React + Vite + TypeScript + Tailwind 4 + Mantine frontend
  (mobile-first; embedded into `zuliserver` via `go:embed`).

The iPhone app, **Zwitch**, now lives in its own repository:
[lsanwick/zwitch](https://github.com/lsanwick/zwitch).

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

### Raspberry Pi by hand (Linux raw-HCI backend)

The [installer](#install-on-a-raspberry-pi) does all of this for you.

Cross-compile on the dev machine (the Pi 3 is a 64-bit kernel, so use arm64):

```sh
cd web && pnpm build:go && cd ..   # embed the UI into cmd/zuliserver/webui/
GOOS=linux GOARCH=arm64 go build -o zulictl ./cmd/zulictl
GOOS=linux GOARCH=arm64 go build -o zuliserver ./cmd/zuliserver
```

The BLE layer is platform-split (`zuli/backend_*.go`): macOS uses
CoreBluetooth; Linux uses go-ble's raw HCI socket backend, which talks
directly to the controller. On the Pi, set it up once:

```sh
sudo systemctl disable --now bluetooth.service   # free hci0 from bluetoothd
sudo rfkill unblock bluetooth
# per binary (one file per setcap invocation; multi-file fails):
sudo setcap cap_net_raw,cap_net_admin+ep ~/zulictl
sudo setcap cap_net_raw,cap_net_admin+ep ~/zuliserver
```

Notes learned the hard way:

- The HCI user channel is exclusive: exactly one BLE client process per
  adapter. Never run zulictl/zuliserver/zuliscan concurrently, and stop
  bluetoothd or the socket init fails with `EBUSY`.
- `scp`ing over an existing binary drops its file caps (new inode) — always
  re-run `setcap` after every copy. When zuliserver runs under systemd, grant
  the caps in the unit instead, so a new binary can never come up without
  them (zuliserver then logs and shows `Bluetooth unavailable: …` rather
  than silently finding no plugs):

  ```ini
  # /etc/systemd/system/zuliserver.service.d/caps.conf
  [Service]
  AmbientCapabilities=CAP_NET_RAW CAP_NET_ADMIN
  CapabilityBoundingSet=CAP_NET_RAW CAP_NET_ADMIN
  ```
- `getcap` is not installed on Raspberry Pi OS by default; verify caps with
  `python3 -c "import os; print(os.getxattr('zuliserver','security.capability').hex())"`.
- Kill a running server before copying its binary over, or `scp` fails.
- The plug fills the command-pipe response asynchronously; the library polls
  briefly, and connect retries a few times because the Pi 3 controller
  intermittently drops the link during GATT discovery.

The UI assets are embedded at build time, so the Pi needs nothing but the
binary.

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

MIT, see [LICENSE](LICENSE). Protocol notes: [wiki](https://github.com/lsanwick/zuli-go/wiki/BLE-Protocol).
