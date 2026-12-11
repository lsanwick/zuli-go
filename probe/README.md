# Zuli Smartplug BLE probe tooling

The Python scripts used to reverse-engineer the plug's BLE protocol,
migrated from the original `lsanwick/zuli` repository (`tools/`, where they
were written before the Go implementation existed). The full protocol
reference they produced lives in the
[wiki](https://github.com/lsanwick/zuli-go/wiki/BLE-Protocol);
raw session evidence (append-only JSONL logs of every request/response) is
vendored in this repository under
[`probe_results/<timestamp>-<name>/`](https://github.com/lsanwick/zuli-go/tree/main/probe_results).

## Setup

Python 3 with [bleak](https://github.com/hbldh/bleak):

```sh
pip install bleak
```

All scripts import helpers from `probe_common.py` in this directory and
write sessions to `probe_results/` next to this directory (i.e. the repo
root).

## Safety

- **Only one BLE client at a time.** Never run these while `zulictl`,
  `zuliserver`, or any other BLE tool holds a connection — the plug only
  advertises while disconnected anyway.
- Destructive commands (factory reset `0x02`) are excluded from sweeps
  unless `--include-destructive` is passed; reset additionally requires a
  magic confirmation suffix to fire.
- Leave the plug in a benign end state: off and disconnected.

## Scripts

| Script | Purpose |
|---|---|
| `probe_common.py` | Shared helpers: scan by advertised name, connect, command-pipe write-then-read (`...ffffff03`, 2 s timeout), `SessionLog` JSONL writer. |
| `probe_scan.py --seconds N` | Scan for `Zuli Smartplug` advertisements. |
| `probe_gatt.py [--listen S]` | Connect and enumerate the GATT table (services, characteristics, properties). |
| `probe_send.py PACKET_HEX [--repeat N]` | Send one raw hex packet (e.g. `1700`) and log the response. |
| `probe_sweep.py [--start N --end N] [--include-destructive]` | Opcode sweep over a range with benign payloads, recording status codes. |
| `probe_deep.py [experiments...]` | Deep sessions: clock round-trips, advertising correlation, mirror commands, etc. |
| `probe_params.py` | Parameter scans: `--command`, `--mode lengths/byte2/packet`, byte-range sweeps. |
| `probe_gaps.py` … `probe_gaps4.py [experiments...]` | Structured follow-up batteries that closed gaps found in the sweep (schedule-info tail, attribute bytes, schedule-enable, …). `probe_gaps2` runs `writeonly2` last by construction. |
| `fit_infotail.py`, `fit_infotail2.py`, `lin_test.py` | Offline analysis: brute-force CRC/hash families against the schedule-info 16-bit tail dataset (all failed — the tail is treated as opaque; see wiki §5). |

Each session run creates `probe_results/<timestamp>-<name>/<phase>.jsonl`
with one JSON record per request/response.
