#!/usr/bin/env python3
"""Deep functional probe: runs a battery of controlled experiments against a
Zuli smartplug in a single BLE connection, logging every request/response.

Experiments:
  baseline   - read all readable characteristics and state-ish commands
  onoff      - on/off/brightness behavior, including +0x80 mirror commands
  mode       - mode get/set round trip
  clock      - clock get, set to a known time, get again, tick check
  power      - repeated power reads to observe measurement behavior
  lengths    - length probing for commands that returned bad-length (15)
  chars      - write probes against the other writable characteristics

Usage:
    python3 tools/probe_deep.py baseline onoff clock
    python3 tools/probe_deep.py            # runs all non-destructive experiments
"""
import argparse
import asyncio
import sys
import os
from datetime import datetime, timedelta

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)

# Characteristic UUIDs discovered during GATT enumeration
SVC_MAIN = "ffffff00-bb13-4e77-8160-18552daf06e1"
CHAR_FLAGS = "ffffff01-bb13-4e77-8160-18552daf06e1"
CHAR_WRITEONLY = "ffffff02-bb13-4e77-8160-18552daf06e1"
CHAR_PIPE = "ffffff03-bb13-4e77-8160-18552daf06e1"
CHAR_STATE = "ffffff04-bb13-4e77-8160-18552daf06e1"
CHAR_SERIAL = "ffffff09-bb13-4e77-8160-18552daf06e1"
SVC_SECOND = "ffffff80-bb13-4e77-8160-18552daf06e1"
CHAR_SECOND = "ffffff81-bb13-4e77-8160-18552daf06e1"

CMD_VERSION_READ = 6
CMD_FLAGS_READ = 7
CMD_CLOCK_SET = 8
CMD_CLOCK_GET = 9
CMD_NETWORK_GET = 11
CMD_MODE_SET = 16
CMD_MODE_GET = 17
CMD_ATTRIBUTE_GET = 22
CMD_ON = 23
CMD_OFF = 24
CMD_READ = 25
CMD_POWER_READ = 32

STATE_COMMANDS = [13, 17, 20, 25, 32, 58]


async def read_char(client, uuid, log, label):
    try:
        value = await client.read_gatt_char(uuid)
        log.log("char_read", label=label, uuid=uuid, data=hexs(value))
        print(f"  {label}: {hexs(value)}")
        return value
    except Exception as e:
        log.log("char_read_error", label=label, uuid=uuid, error=str(e))
        print(f"  {label}: ERROR {e}")
        return None


async def exp_baseline(client, log):
    print("\n== BASELINE ==")
    for label, uuid in [("flags(01)", CHAR_FLAGS), ("state(04)", CHAR_STATE),
                        ("serial(09)", CHAR_SERIAL), ("second(81)", CHAR_SECOND)]:
        await read_char(client, uuid, log, label)
    for cmd in STATE_COMMANDS:
        try:
            resp = await send_command(client, bytearray([cmd]))
            log.log("state_cmd", command=cmd, response=hexs(resp))
            print(f"  cmd {cmd}: {hexs(resp)}")
        except Exception as e:
            log.log("state_cmd_error", command=cmd, error=str(e))
        await asyncio.sleep(0.05)


async def exp_onoff(client, log):
    print("\n== ON/OFF/BRIGHTNESS ==")
    scenarios = [
        ("off", bytearray([CMD_OFF])),
        ("on brightness=0", bytearray([CMD_ON, 0, 0, 0, 0, 0, 0, 0, 0])),
        ("on brightness=50", bytearray([CMD_ON, 0, 0, 0, 0, 50, 0, 0, 0])),
        ("on brightness=100", bytearray([CMD_ON, 0, 0, 0, 0, 100, 0, 0, 0])),
        ("mirror off (152)", bytearray([CMD_OFF + 0x80])),
        ("mirror on brightness=50 (151)",
         bytearray([CMD_ON + 0x80, 0, 0, 0, 0, 50, 0, 0, 0])),
    ]
    for label, packet in scenarios:
        try:
            resp = await send_command(client, packet)
            log.log("onoff", label=label, request=hexs(packet),
                    response=hexs(resp))
            print(f"  {label}: req={hexs(packet)} resp={hexs(resp)}")
        except Exception as e:
            log.log("onoff_error", label=label, error=str(e))
            print(f"  {label}: ERROR {e}")
        # Read state after each change
        for cmd in [13, 25]:
            try:
                resp = await send_command(client, bytearray([cmd]))
                log.log("onoff_state", after=label, command=cmd,
                        response=hexs(resp))
                print(f"    state cmd {cmd}: {hexs(resp)}")
            except Exception as e:
                log.log("onoff_state_error", after=label, command=cmd,
                        error=str(e))
        await read_char(client, CHAR_STATE, log, f"state char after {label}")
        await asyncio.sleep(0.3)
    # Leave the plug off at the end
    try:
        await send_command(client, bytearray([CMD_OFF]))
        log.log("onoff", label="final off", request="18", response="")
    except Exception:
        pass


async def exp_mode(client, log):
    print("\n== MODE ==")
    original = None
    try:
        resp = await send_command(client, bytearray([CMD_MODE_GET]))
        original = resp
        log.log("mode", label="get original", response=hexs(resp))
        print(f"  original mode: {hexs(resp)}")
    except Exception as e:
        log.log("mode_error", label="get original", error=str(e))
    for mode_val, label in [(0, "appliance(0)"), (1, "dimmable(1)")]:
        try:
            resp = await send_command(client, bytearray([CMD_MODE_SET, mode_val]))
            log.log("mode", label=f"set {label}", response=hexs(resp))
            print(f"  set {label}: resp={hexs(resp)}")
            resp = await send_command(client, bytearray([CMD_MODE_GET]))
            log.log("mode", label=f"get after {label}", response=hexs(resp))
            print(f"  get after {label}: {hexs(resp)}")
        except Exception as e:
            log.log("mode_error", label=label, error=str(e))
        await asyncio.sleep(0.2)
    # Restore original mode if we know it
    if original is not None and len(original) >= 3:
        try:
            await send_command(client, bytearray([CMD_MODE_SET, original[2]]))
            log.log("mode", label="restore", response="")
            print("  restored original mode")
        except Exception:
            pass


async def exp_clock(client, log):
    print("\n== CLOCK ==")
    try:
        resp = await send_command(client, bytearray([CMD_CLOCK_GET]))
        log.log("clock", label="get before", response=hexs(resp))
        print(f"  before: {hexs(resp)}")
    except Exception as e:
        log.log("clock_error", label="get before", error=str(e))

    # Set to a known time: 2026-12-08 23:45:30, Tuesday
    now = datetime(2026, 12, 8, 23, 45, 30)
    year = now.year.to_bytes(2, "big")
    weekday = ((now.weekday() + 1) % 7) + 1  # match zcs.set_clock convention
    packet = bytearray([CMD_CLOCK_SET, year[0], year[1], now.month, now.day,
                        weekday, now.hour, now.minute, now.second])
    try:
        resp = await send_command(client, packet)
        log.log("clock", label="set", request=hexs(packet), response=hexs(resp))
        print(f"  set to {now}: req={hexs(packet)} resp={hexs(resp)}")
    except Exception as e:
        log.log("clock_error", label="set", error=str(e))

    await asyncio.sleep(1)
    try:
        resp = await send_command(client, bytearray([CMD_CLOCK_GET]))
        log.log("clock", label="get after set", response=hexs(resp))
        print(f"  after set: {hexs(resp)}")
    except Exception as e:
        log.log("clock_error", label="get after set", error=str(e))

    # Tick check: wait 5 seconds and read again
    await asyncio.sleep(5)
    try:
        resp = await send_command(client, bytearray([CMD_CLOCK_GET]))
        log.log("clock", label="get after 5s", response=hexs(resp))
        print(f"  after 5s:   {hexs(resp)}")
    except Exception as e:
        log.log("clock_error", label="get after 5s", error=str(e))


async def exp_power(client, log):
    print("\n== POWER ==")
    for i in range(3):
        try:
            resp = await send_command(client, bytearray([CMD_POWER_READ]))
            log.log("power", iteration=i, response=hexs(resp))
            print(f"  read {i}: {hexs(resp)}")
        except Exception as e:
            log.log("power_error", iteration=i, error=str(e))
        await asyncio.sleep(0.5)


async def exp_lengths(client, log):
    print("\n== LENGTH PROBING ==")
    # Commands that returned bad-length (15) during the sweep
    candidates = [6, 8, 10, 12, 16, 18, 19, 21, 23, 24, 49, 51, 52, 59, 60]
    for cmd in candidates:
        accepted = None
        for length in range(1, 17):
            packet = bytearray([cmd]) + bytearray([0] * (length - 1))
            try:
                resp = await send_command(client, packet)
            except Exception as e:
                log.log("length_error", command=cmd, length=length,
                        error=str(e))
                break
            status = resp[1] if len(resp) >= 2 else None
            log.log("length_probe", command=cmd, length=length,
                    request=hexs(packet), response=hexs(resp), status=status)
            if status != 15:
                accepted = (length, hexs(resp))
                print(f"  cmd {cmd}: length {length} -> status {status} "
                      f"resp={hexs(resp)}  <== ACCEPTED")
                break
            await asyncio.sleep(0.03)
        if accepted is None:
            print(f"  cmd {cmd}: no accepted length in 1..16")
        else:
            print(f"  cmd {cmd}: accepted at length {accepted[0]}")


async def exp_chars(client, log):
    print("\n== OTHER CHARACTERISTICS ==")
    # Try writing a benign command (clock get) to the write-only characteristic
    # and see if it produces a response anywhere readable.
    for target_label, target_uuid in [("writeonly(02)", CHAR_WRITEONLY),
                                      ("state(04)", CHAR_STATE),
                                      ("second(81)", CHAR_SECOND)]:
        packet = bytearray([CMD_CLOCK_GET])
        try:
            await client.write_gatt_char(target_uuid, data=packet,
                                         response=True)
            log.log("char_write", target=target_label, request=hexs(packet))
            print(f"  wrote clock-get to {target_label}: OK")
        except Exception as e:
            log.log("char_write_error", target=target_label, error=str(e))
            print(f"  wrote clock-get to {target_label}: ERROR {e}")
            continue
        # Read back all readable characteristics to see if anything changed
        for label, uuid in [("flags(01)", CHAR_FLAGS), ("pipe(03)", CHAR_PIPE),
                            ("state(04)", CHAR_STATE)]:
            await read_char(client, uuid, log, f"after write to {target_label}: {label}")
        await asyncio.sleep(0.2)


async def read_state_sources(client, log, label):
    """Read every candidate on/off-state source and return a dict."""
    snapshot = {}
    for clabel, uuid in [("flags01", CHAR_FLAGS), ("state04", CHAR_STATE),
                         ("second81", CHAR_SECOND)]:
        try:
            value = await client.read_gatt_char(uuid)
            snapshot[clabel] = hexs(value)
        except Exception as e:
            snapshot[clabel] = f"ERR:{e}"
    for cmd in [13, 20, 25, 32, 58]:
        try:
            resp = await send_command(client, bytearray([cmd]))
            snapshot[f"cmd{cmd}"] = hexs(resp)
        except Exception as e:
            snapshot[f"cmd{cmd}"] = f"ERR:{e}"
        await asyncio.sleep(0.03)
    log.log("state_snapshot", label=label, **snapshot)
    print(f"  [{label}] " + " ".join(f"{k}={v}" for k, v in snapshot.items()))
    return snapshot


async def exp_unsupported(client, log):
    print("\n== VERIFY 'UNSUPPORTED' COMMANDS ==")
    # Commands the sweep flagged as status 12, plus schedule-enable (50) which
    # returned an empty response. Try a couple of length variants for each.
    probes = {
        33: [bytearray([33, 0])],                 # energy read info
        34: [bytearray([34, 0])],                 # energy read accum
        35: [bytearray([35, 0, 0, 0])],           # energy read latch (id=0)
        50: [bytearray([50, 1]), bytearray([50, 1, 1])],  # schedule enable
        80: [bytearray([80, 0]), bytearray([80, 1])],     # default output set
        81: [bytearray([81, 0])],                 # default output get
        126: [bytearray([126, 0])],               # bookmark
        127: [bytearray([127, 0])],               # batch
    }
    for cmd, packets in probes.items():
        for packet in packets:
            try:
                resp = await send_command(client, packet)
                status = resp[1] if len(resp) >= 2 else None
                log.log("unsupported_probe", command=cmd, request=hexs(packet),
                        response=hexs(resp), status=status)
                print(f"  cmd {cmd} req={hexs(packet)} resp={hexs(resp)} "
                      f"status={status}")
            except Exception as e:
                log.log("unsupported_probe_error", command=cmd,
                        request=hexs(packet), error=str(e))
                print(f"  cmd {cmd} req={hexs(packet)} ERROR {e}")
            await asyncio.sleep(0.1)
        # For cmd 50, wait and re-read the pipe in case the response is delayed
        if cmd == 50:
            await asyncio.sleep(0.5)
            try:
                resp = await client.read_gatt_char(CHAR_PIPE)
                log.log("delayed_read", command=50, response=hexs(resp))
                print(f"  cmd 50 delayed pipe read: {hexs(resp)}")
            except Exception as e:
                print(f"  cmd 50 delayed read ERROR {e}")


async def exp_newcmds(client, log):
    print("\n== NEW COMMANDS (not in zcs.py) ==")
    # cmd 13: get-like, returns a single byte
    for _ in range(2):
        resp = await send_command(client, bytearray([13]))
        log.log("newcmd", command=13, response=hexs(resp))
        print(f"  cmd 13: {hexs(resp)}")
        await asyncio.sleep(0.1)
    # cmd 20: get-like, returns 8 bytes
    resp = await send_command(client, bytearray([20]))
    log.log("newcmd", command=20, response=hexs(resp))
    print(f"  cmd 20: {hexs(resp)}")
    # cmd 58: get-like, returns 2 bytes
    resp = await send_command(client, bytearray([58]))
    log.log("newcmd", command=58, response=hexs(resp))
    print(f"  cmd 58: {hexs(resp)}")
    # cmd 12: set-like with one param byte; vary the param
    for p in [0, 1, 2]:
        resp = await send_command(client, bytearray([12, p]))
        log.log("newcmd", command=12, param=p, response=hexs(resp))
        print(f"  cmd 12 param={p}: {hexs(resp)}")
        await asyncio.sleep(0.1)
    # cmd 18 (8 bytes) and cmd 19 (5 bytes): set-like, all-zero accepted
    resp = await send_command(client, bytearray([18]) + bytearray(7))
    log.log("newcmd", command=18, response=hexs(resp))
    print(f"  cmd 18 (8 zero bytes): {hexs(resp)}")
    resp = await send_command(client, bytearray([19]) + bytearray(4))
    log.log("newcmd", command=19, response=hexs(resp))
    print(f"  cmd 19 (5 zero bytes): {hexs(resp)}")
    # cmd 59, 60: returned status 4 with a single byte
    for cmd in [59, 60]:
        resp = await send_command(client, bytearray([cmd]))
        log.log("newcmd", command=59 if cmd == 59 else 60, response=hexs(resp))
        print(f"  cmd {cmd}: {hexs(resp)}")
        await asyncio.sleep(0.1)


async def exp_state2(client, log):
    print("\n== RELAY STATE HUNT ==")
    # Switch to dimmable so brightness is meaningful, then compare state
    # sources across off / on-100 / on-10 to find the state/brightness bytes.
    try:
        await send_command(client, bytearray([CMD_MODE_SET, 1]))  # dimmable
        log.log("state2", label="set dimmable")
        print("  set dimmable mode")
    except Exception as e:
        log.log("state2_error", label="set dimmable", error=str(e))
    await asyncio.sleep(0.2)

    await read_state_sources(client, log, "pre-on (appliance->dimmable)")

    on100 = bytearray([CMD_ON, 0, 0, 0, 0, 100, 0, 0, 0])
    resp = await send_command(client, on100)
    log.log("state2", label="on 100", request=hexs(on100), response=hexs(resp))
    print(f"  on brightness=100: resp={hexs(resp)}")
    await asyncio.sleep(0.3)
    await read_state_sources(client, log, "on-100")

    on10 = bytearray([CMD_ON, 0, 0, 0, 0, 10, 0, 0, 0])
    resp = await send_command(client, on10)
    log.log("state2", label="on 10", request=hexs(on10), response=hexs(resp))
    print(f"  on brightness=10: resp={hexs(resp)}")
    await asyncio.sleep(0.3)
    await read_state_sources(client, log, "on-10")

    off = bytearray([CMD_OFF, 0, 0, 0])
    resp = await send_command(client, off)
    log.log("state2", label="off", request=hexs(off), response=hexs(resp))
    print(f"  off: resp={hexs(resp)}")
    await asyncio.sleep(0.3)
    await read_state_sources(client, log, "off")

    # Restore appliance mode
    try:
        await send_command(client, bytearray([CMD_MODE_SET, 0]))
        log.log("state2", label="restore appliance")
        print("  restored appliance mode")
    except Exception:
        pass


EXPERIMENTS = {
    "baseline": exp_baseline,
    "onoff": exp_onoff,
    "mode": exp_mode,
    "clock": exp_clock,
    "power": exp_power,
    "lengths": exp_lengths,
    "chars": exp_chars,
    "unsupported": exp_unsupported,
    "newcmds": exp_newcmds,
    "state2": exp_state2,
}


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("experiments", nargs="*",
                        choices=list(EXPERIMENTS.keys()),
                        help="experiments to run (default: all)")
    args = parser.parse_args()
    to_run = args.experiments or list(EXPERIMENTS.keys())

    session_dir = new_session_dir("deep")
    log = SessionLog(session_dir, "deep")
    print(f"Session: {session_dir}")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1

    client = await connect(device)
    log.log("connected", address=device.address)
    print(f"Connected to {device.address}")

    try:
        for name in to_run:
            await EXPERIMENTS[name](client, log)
    finally:
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))