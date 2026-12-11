# iOS App Plan — Zuli Smartplug direct from the phone

Status: **plan + Phase 0 done** (protocol port `ios/ZuliKit` with unit tests).
Everything below assumes the reverse-engineered protocol in
[`.wiki/BLE-Protocol.md`](../.wiki/BLE-Protocol.md) and the Go reference
implementation in [`zuli/`](../zuli) — the iOS work is a *port*, not new
reverse engineering.

## 1. Goal

An iOS app that scans for Zuli Smartplugs, connects, and controls them
directly over CoreBluetooth: on/off, brightness, power metering, schedules,
clock/brightness sync — no Go server involved.

Non-goals (for now): multi-plug concurrent control (the protocol/hardware
reality is **one BLE connection at a time**; same rule as the Go side),
cloud features, Android.

## 2. Layered architecture

Three layers, mirroring the Go repo's separation:

| Layer | Go counterpart | iOS form |
|---|---|---|
| **Protocol & models** | `zuli/` package | `ios/ZuliKit` — SPM library, Foundation-only, 100% unit-testable off-device (done in Phase 0) |
| **BLE session** | `internal/hub` + `zuli/device.go` | `ios/ZuliKitBLE` — SPM library wrapping CoreBluetooth (Phase 1) |
| **App UI** | `cmd/zuliserver` web UI | SwiftUI app target (Phase 2) |

Why keep ZuliKit free of CoreBluetooth: it can be developed and tested with
just the Command Line Tools (`swift test` on macOS) — no Xcode, no device.
The CoreBluetooth layer stays thin: translation of GATT events into the same
command-exchange semantics the Go code has.

### Proposed repo layout

```
ios/
  PLAN.md            ← this file
  ZuliKit/           ← SPM: protocol codec + models (Phase 0, done)
  ZuliKitBLE/        ← SPM: CoreBluetooth scanner/session (Phase 1)
  ZuliiOS/           ← Xcode app project (SwiftUI), depends on both packages
```

## 3. Protocol essentials (the port contract)

All facts verified against the Go implementation and on-device probing; see
`.wiki/BLE-Protocol.md` for the full write-up.

- **GATT**: service `aca2bce0-bb13-4e77-8160-18552daf06e1`;
  command pipe `ffffff03-…`, state `ffffff04-…`, serial `ffffff09-…`
  (plain ASCII read, e.g. `ZSP10100A…` — used to key stored state).
- **Command pipe**: write request `[opcode, payload…]`, then **poll-read**
  the same characteristic for `[opcode, status, payload…]`. The plug fills
  the response asynchronously: poll every ~25 ms, deadline ~2 s (Go
  `Device.Command` does exactly this).
- **Packet quirks** (each one cost probing pain, all encoded in ZuliKit):
  - ON = `17 00 00 00 00 [brightness] 00 00 00` (9 bytes; brightness clamped
    0–100); OFF = `18 00 00 00` — must be exactly 4 bytes or the plug replies
    BAD_LENGTH.
  - Attribute set (brightness config) = `15` with a 7-byte payload
    payload `[brightness, 80 00 fa 80 00 fa]` — the constant tail is
    firmware-required (other values → constraint violation, other lengths →
    BAD_LENGTH).
  - Schedule records are 10 wire bytes
    `[00, action, 00, 00, hh, mm, ss, weekdays, enabled, id]`; weekdays is a
    **Sunday-first bitmask** (bit 0 = Sunday, `0x7f` = every day); Monday-first
    index *i* maps to bit `(i+1) % 7`. Remove matches by content
    (`34 00 …`), remove-all needs the magic confirmation `35 b4 3c`.
  - Clock is 8 wire bytes, year big-endian, weekday **Sunday = 1 … Saturday = 7**
    (matches `Calendar`/CoreBluetooth weekday numbering — convenient).
- **Advertisement**: name `Zuli Smartplug`, company ID `0x0195`,
  manufacturer data `8c ee [brightness] 00 00 02`; brightness 0 = off.
  The plug **only advertises while disconnected** — a connected plug is
  invisible to scanning.
- **Connection lifecycle** (port from `zuli/device.go` + `internal/hub`):
  connect → discover the three characteristics (fail hard if the command
  pipe is missing) → serialized command worker (one command in flight) →
  retry profile discovery up to 3× with ~300 ms backoff → op timeout ~25 s.
  Sync (`zuli/sync.go`) reconciles schedules/clock/configured-brightness
  against a stored `DesiredState` because **the plug loses schedules and its
  clock on power loss**.

## 4. iOS-specific design notes

- **Permissions**: Info.plist needs
  `NSBluetoothAlwaysUsageDescription`. Request Bluetooth authorization on
  first use, not at launch.
- **Background modes**: declare `bluetooth-central` only if/when background
  operation is actually needed (Phase 3). The plug runs its own schedules
  onboard, so the app does *not* need to be alive to make automation work —
  foreground-first is a legitimate product decision.
- **⚠️ iOS 26 background relaunch rules (TN3115)**: on iOS 26 the system only
  relaunches apps for Bluetooth state restoration when they hold a system
  connection/Accessories session (e.g. AccessorySetupKit-managed accessories).
  A plain third-party GATT peripheral like the Zuli plug may *not* get the app
  relaunched in the background anymore. Mitigation: design for foreground
  control + onboard schedules; treat background connectivity as best-effort.
  Re-verify against current Apple docs before shipping (the rules changed in
  iOS 26; this plan was written 2026-12).
- **State restoration**: use `CBConnectViewController`/`retrievePeripherals`
  only for peripherals we discovered+connected in this install; persisted
  peripheral identifiers across reboots are unreliable.
- **Concurrency**: CoreBluetooth callbacks arrive on the manager's queue;
  port Go's serialized worker as an actor (`ZuliKitBLE`), with the same
  one-command-in-flight rule.

## 5. Phases & milestones

### Phase 0 — Protocol port ✅ (this commit)
- `ios/ZuliKit`: UUIDs, opcodes, status codes, packet builders, response
  parsers, `ScheduleRecord`, `ClockTime`, power reading, advertisement
  decoding model — 1:1 port of the Go `zuli` package's non-BLE surface.
- Unit tests port the Go test vectors (`zuli/protocol_test.go`,
  `zuli/state_test.go`): ON/OFF byte-exact, brightness clamping, power
  decode (43 mA / 4838 mW / pf 0.943 vector), schedule weekday bitmask
  (Mon+Thu → `0x12`) round-trips, clock encode/decode.
- Runs on macOS via `swift test` (or `scripts/verify.sh` where SwiftPM is
  broken, as on this machine's CLT-only setup).

### Phase 1 — CoreBluetooth session (`ZuliKitBLE`)
- `ZuliScanner`: CBCentralManager scan filtered on `Zuli Smartplug` name /
  service UUID; publish discovered plugs (name, RSSI, advertised brightness).
- `ZuliPlugSession` (actor): connect, discover characteristics, the
  write-then-poll-read command exchange (25 ms poll / 2 s deadline),
  `on/off/read/power/schedules/clock/serial` operations mirroring
  `zuli.Device`, reconnect/backoff policy from `internal/hub`.
- Manual hardware test on a real plug (see safety rules below).
- **Blocked on**: full Xcode install (this machine currently has Command
  Line Tools only — `xcodebuild` fails). Note: the CLT's SwiftPM is also
  broken (Swift 6.3.3 ManifestAPI fails to link any manifest with an
  undefined `Package.__allocating_init` symbol — even `swift package init`
  output), so `swift test` doesn't run here either. Until Xcode (or a
  healthy CLT) is installed, verify the codec with
  `ios/ZuliKit/scripts/verify.sh` (plain `swiftc`, no SwiftPM).

### Phase 2 — SwiftUI app (`ZuliiOS`)
- Screens: scan list → plug detail (on/off toggle, brightness slider, live
  power meter), schedule editor, sync status.
- DesiredState store (mirrors `zuli/state.go` FileStore semantics) in
  UserDefaults/SwiftData keyed by serial; run Sync after every connect.
- Live-updating UI from session events (state characteristic notifications +
  polling).

### Phase 3 — Polish
- Settings, multiple plugs registry (one connected at a time), haptics,
  widgets/Shortcuts for quick on/off, evaluate AccessorySetupKit / background
  behavior per current TN3115 guidance, App Store prep.

## 6. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| iOS 26 stops relaunching plain-BLE apps in background | Background control may be impossible | Foreground-first design; onboard schedules do the automation; revisit AccessorySetupKit |
| Firmware quirks (constant attribute tail, 4-byte OFF, content-match remove) | Silent command failures | Encoded + unit-tested in ZuliKit; surface status codes verbatim in UI |
| Plug loses schedules/clock on power loss | Automation breaks after outage | Port of `Sync` runs on every connect (idempotent reconcile) |
| Only one BLE connection at a time | Server + app can fight over the plug | Same rule as Go tooling: never run two clients; app shows a warning if server is running |
| Response timing (async pipe fill) | Flaky reads | Poll-read loop identical to Go (25 ms / 2 s); retry command once on timeout |
| No full Xcode on dev machine | Can't build app/SDK targets; CLT SwiftPM is broken too | Install Xcode; meanwhile verify ZuliKit via `ios/ZuliKit/scripts/verify.sh` |

## 7. Testing strategy

- **Unit** (now): byte-exact packet/response vectors ported from Go tests —
  they are ground truth from a real plug.
- **Characterization**: any new on-device capture goes into
  `Tests/ZuliKitTests/Fixtures` with the opcode annotated, so protocol
  knowledge accumulates in the repo.
- **Hardware**: manual runs against a real plug, following the repo's safety
  rules — one BLE client at a time, leave the plug disconnected and powered
  off when done. Never test concurrently with `zuliserver`/`zulictl`.

## 8. Dev loop

- Protocol/models: `cd ios/ZuliKit && swift test` once Xcode (or a healthy
  CLT) is installed. On this machine (broken CLT SwiftPM) use
  `ios/ZuliKit/scripts/verify.sh` — same vectors, plain `swiftc`.
- App/BLE layers: requires full Xcode (`xcodebuild`); build & run on a
  physical iOS device (the simulator has no CoreBluetooth).
