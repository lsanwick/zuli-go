#!/usr/bin/env python3
"""Follow-up gap probe #2 for the Zuli smartplug protocol.

Fills the gaps left by probe_gaps.py:
  baseline     - fresh state snapshot after the 08:35 disconnect
  statecorr    - cmd 0x0d/0x11/0x14/0x19/0x20/0x3a across mode x power states
  removelens   - correct schedule-remove packet shape (9-byte zcs form vs others)
  infotrail    - schedule-info trailing bytes: content checksum vs generation
  attr         - attribute (0x15/0x16) get/set replay with observed effect
  sched_enable - cmd 0x32 with late-response pickup and record inspection
  cmd3a        - cmd 0x3a semantics in both modes
  advcorr      - manufacturer advertising payload vs device state (connected)
  writeonly2   - ffffff02 = 01 (reboot?) test; DISRUPTIVE, always runs LAST

Usage:
    python3 tools/probe_gaps2.py [baseline statecorr ... ]
"""
import argparse
import asyncio
import sys
import os
from collections import OrderedDict
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)
from probe_gaps import cmd, read_char, write_char

CHAR_FLAGS = "ffffff01-bb13-4e77-8160-18552daf06e1"
CHAR_WRITEONLY = "ffffff02-bb13-4e77-8160-18552daf06e1"
CHAR_STATE = "ffffff04-bb13-4e77-8160-18552daf06e1"
CHAR_SERIAL = "ffffff09-bb13-4e77-8160-18552daf06e1"
CHAR_SECOND = "ffffff81-bb13-4e77-8160-18552daf06e1"

REMOVE_ALL = [53, 0xB4, 0x3C]  # [0x35] + 46140 big-endian; confirmed working

REC_ON_0730 = bytearray([0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0])
REC_OFF_2215 = bytearray([0, 2, 0, 0, 22, 15, 0, 0x7F, 1, 0])


async def cmd_late(client, log, label, packet, note=""):
    """send_command, but on read timeout also try one bare read to catch a
    late/queued pipe response."""
    try:
        resp = await send_command(client, bytearray(packet), timeout=3.0)
        log.log("cmd", label=label, request=hexs(packet), response=hexs(resp),
                note=note)
        print(f"  {label}: req={hexs(packet)} resp={hexs(resp)}")
        return resp
    except Exception as e:
        log.log("cmd_error", label=label, request=hexs(packet), error=str(e),
                note=note)
        print(f"  {label}: {type(e).__name__} {e}")
        try:
            resp = await client.read_gatt_char(
                "ffffff03-bb13-4e77-8160-18552daf06e1")
            log.log("late_read", label=label, response=hexs(resp))
            print(f"  {label}: late read -> {hexs(resp)}")
            return resp
        except Exception as e2:
            log.log("late_read_error", label=label, error=str(e2))
            print(f"  {label}: late read also failed")
            return None


async def exp_baseline(client, log):
    print("\n== BASELINE ==")
    for uuid, label in [(CHAR_FLAGS, "flags01"), (CHAR_STATE, "state04"),
                        (CHAR_SERIAL, "serial09"), (CHAR_SECOND, "second81")]:
        await read_char(client, uuid, log, label)
    await cmd(client, log, "version", [6, 0])
    await cmd(client, log, "flags", [7])
    await cmd(client, log, "mode get", [17, 0])
    await cmd(client, log, "clock get (pre-set)", [9])
    await cmd(client, log, "info", [48, 0])
    for i in (1, 2, 3):
        await cmd(client, log, f"sched get {i}", [49, i])
    for c, label in [(13, "state 0d"), (20, "read 14"), (25, "read 19"),
                     (32, "power 20"), (58, "cmd 3a")]:
        await cmd(client, log, label, [c])
    # set the clock to now and read it back
    now = datetime.now()
    year = now.year.to_bytes(2, "big")
    weekday = ((now.weekday() + 1) % 7) + 1
    pkt = [8, year[0], year[1], now.month, now.day, weekday,
           now.hour, now.minute, now.second]
    await cmd(client, log, "clock set now", pkt)
    await cmd(client, log, "clock get after set", [9])


async def exp_statecorr(client, log):
    print("\n== STATE CORRELATION ==")

    async def snap(label):
        for c, name in [(13, "0d"), (17, "11"), (20, "14"), (25, "19"),
                        (32, "20"), (58, "3a")]:
            pkt = [c, 0] if c == 17 else [c]
            await cmd(client, log, f"{label}/{name}", pkt)

    await cmd(client, log, "mode appliance", [16, 0])
    await asyncio.sleep(0.3)
    await cmd(client, log, "off", [24, 0, 0, 0])
    await asyncio.sleep(0.2)
    await snap("appl-off")
    await cmd(client, log, "on100", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await asyncio.sleep(0.2)
    await snap("appl-on100")
    await cmd(client, log, "mode dimmable", [16, 1])
    await asyncio.sleep(0.3)
    await cmd(client, log, "on10", [23, 0, 0, 0, 0, 10, 0, 0, 0])
    await asyncio.sleep(0.2)
    await snap("dimm-on10")
    await cmd(client, log, "on100", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await asyncio.sleep(0.2)
    await snap("dimm-on100")
    await cmd(client, log, "off", [24, 0, 0, 0])
    await asyncio.sleep(0.2)
    await snap("dimm-off")


async def exp_removelens(client, log):
    print("\n== REMOVE LENGTHS ==")
    await cmd(client, log, "remove-all", REMOVE_ALL)
    await cmd(client, log, "add A on@07:30", [51] + list(REC_ON_0730))
    await cmd(client, log, "add B off@22:15", [51] + list(REC_OFF_2215))
    await cmd(client, log, "info", [48, 0])
    # V1: zcs form [0x34, 0x00] + rec[1:8]  (9 bytes)
    await cmd(client, log, "remove V1 zcs-anon (A)",
              [52, 0] + list(REC_ON_0730[1:8]))
    await cmd(client, log, "info after V1", [48, 0])
    # V2: index-first [0x34, idx] + rec[1:8] on B (idx=1, 1-based)
    await cmd(client, log, "remove V2 idx=1 (B)",
              [52, 1] + list(REC_OFF_2215[1:8]))
    await cmd(client, log, "info after V2", [48, 0])
    # V3: full-leading [0x34] + rec[0:8]
    await cmd(client, log, "remove V3 rec[0:8] (B)", [52] + list(REC_OFF_2215[0:8]))
    await cmd(client, log, "info after V3", [48, 0])
    # cleanup
    await cmd(client, log, "remove-all cleanup", REMOVE_ALL)
    await cmd(client, log, "info after cleanup", [48, 0])


async def exp_infotrail(client, log):
    print("\n== INFO TRAILING BYTES ==")
    await cmd(client, log, "info fresh", [48, 0])
    await cmd(client, log, "add r1 on@07:30", [51] + list(REC_ON_0730))
    await cmd(client, log, "info +r1", [48, 0])
    await cmd(client, log, "add r2 off@22:15", [51] + list(REC_OFF_2215))
    await cmd(client, log, "info +r2", [48, 0])
    # remove r1, then re-add with minutes+1: content-variance test
    await cmd(client, log, "remove r1", [52, 0] + list(REC_ON_0730[1:8]))
    await cmd(client, log, "info r1-removed", [48, 0])
    r1b = bytearray(REC_ON_0730)
    r1b[5] = 31
    await cmd(client, log, "add r1b on@07:31", [51] + list(r1b))
    await cmd(client, log, "info r1b", [48, 0])
    await cmd(client, log, "remove-all", REMOVE_ALL)
    await cmd(client, log, "info empty", [48, 0])


async def exp_attr(client, log):
    print("\n== ATTRIBUTES ==")
    await cmd(client, log, "read14 before", [20])
    g = await cmd(client, log, "attr get", [22])
    if g and len(g) >= 9:
        payload = g[2:]  # 7-byte attribute payload after opcode+status
        await cmd(client, log, "attr set replay", [21] + list(payload))
        await cmd(client, log, "attr get after replay", [22])
        varied = bytearray(payload)
        varied[0] = 0x32
        await cmd(client, log, "attr set varied[0]=0x32", [21] + list(varied))
        await cmd(client, log, "attr get after vary", [22])
        await cmd(client, log, "read14 after vary", [20])
        await cmd(client, log, "attr set restore", [21] + list(payload))
        await cmd(client, log, "attr get after restore", [22])


async def exp_sched_enable(client, log):
    print("\n== SCHEDULE ENABLE (0x32) ==")
    await cmd(client, log, "remove-all", REMOVE_ALL)
    await cmd(client, log, "add rec enabled=1", [51] + list(REC_ON_0730))
    await cmd(client, log, "get1 baseline", [49, 1])
    for pkt in ([50, 0], [50, 1], [50, 0, 1], [50, 1, 1], [50, 0, 0],
                [50, 1, 0], [50] + list(REC_ON_0730)):
        await cmd_late(client, log, f"enable {hexs(pkt)}", pkt)
        await asyncio.sleep(0.3)
        await cmd(client, log, f"get1 after {hexs(pkt)}", [49, 1])
    await cmd(client, log, "remove-all cleanup", REMOVE_ALL)


async def exp_cmd3a(client, log):
    print("\n== CMD 0x3A ==")
    await cmd(client, log, "mode get", [17, 0])
    await cmd(client, log, "3a bare", [58])
    for p in range(6):
        await cmd(client, log, f"3a param {p}", [58, p])
    await cmd(client, log, "mode appliance", [16, 0])
    await asyncio.sleep(0.3)
    await cmd(client, log, "3a bare appliance", [58])
    for p in (0, 1):
        await cmd(client, log, f"3a appliance param {p}", [58, p])
    await cmd(client, log, "mode dimmable", [16, 1])


async def exp_advcorr(client, log):
    print("\n== ADVERTISING CORRELATION ==")
    from bleak import BleakScanner

    collected = []

    def cb(device, adv):
        name = adv.local_name or device.name or ""
        if name == "Zuli Smartplug":
            collected.append({"rssi": adv.rssi,
                              "mfr": {str(k): v.hex()
                                      for k, v in adv.manufacturer_data.items()},
                              "svc": [str(s) for s in (adv.service_uuids or [])]})

    async def scan_phase(label, seconds=3.0):
        collected.clear()
        scanner = BleakScanner(detection_callback=cb, scanning_mode="active")
        await scanner.start()
        await asyncio.sleep(seconds)
        await scanner.stop()
        uniq, seen = [], set()
        for c in collected:
            key = tuple(sorted(c["mfr"].items()))
            if key not in seen:
                seen.add(key)
                uniq.append(c)
        log.log("adv_phase", label=label, frames=len(collected), unique=uniq)
        print(f"  {label}: {len(collected)} frames")
        for u in uniq:
            print(f"    mfr={u['mfr']} rssi={u['rssi']}")

    await cmd(client, log, "mode appliance", [16, 0])
    await cmd(client, log, "off", [24, 0, 0, 0])
    await scan_phase("appl-off")
    await cmd(client, log, "on100", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await scan_phase("appl-on100")
    await cmd(client, log, "mode dimmable", [16, 1])
    await scan_phase("dimm-on100")
    await cmd(client, log, "on50", [23, 0, 0, 0, 0, 50, 0, 0, 0])
    await scan_phase("dimm-on50")
    await cmd(client, log, "off", [24, 0, 0, 0])
    await scan_phase("dimm-off")


async def exp_writeonly2(client, log):
    print("\n== WRITEONLY2 (DISRUPTIVE, LAST) ==")
    await cmd(client, log, "pre-write state", [13])
    ok = await write_char(client, CHAR_WRITEONLY, b"\x01", log,
                          "writeonly2 01 (reboot?)")
    if not ok:
        return
    await asyncio.sleep(3)
    try:
        resp = await send_command(client, bytearray([6, 0]), timeout=3.0)
        log.log("cmd", label="post-write version", response=hexs(resp))
        print(f"  pipe alive after write: {hexs(resp)}")
    except Exception as e:
        log.log("cmd_error", label="post-write version", error=str(e))
        print(f"  pipe dead after write: {e}")
        # try to reconnect and see if the device rebooted
        device, adv = await find_zuli(timeout=15.0)
        if device is None:
            log.log("reconnect", result="not found")
            print("  device not advertising after write")
            return
        try:
            client2 = await connect(device)
            log.log("reconnect", result="ok")
            print("  reconnected; reading state")
            resp = await send_command(client2, bytearray([6, 0]), timeout=3.0)
            log.log("cmd", label="post-reboot version", response=hexs(resp))
            await client2.disconnect()
        except Exception as e:
            log.log("reconnect", result="failed", error=str(e))
            print(f"  reconnect failed: {e}")


EXPERIMENTS = OrderedDict([
    ("baseline", exp_baseline),
    ("statecorr", exp_statecorr),
    ("removelens", exp_removelens),
    ("infotrail", exp_infotrail),
    ("attr", exp_attr),
    ("sched_enable", exp_sched_enable),
    ("cmd3a", exp_cmd3a),
    ("advcorr", exp_advcorr),
    ("writeonly2", exp_writeonly2),
])


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("experiments", nargs="*",
                        choices=list(EXPERIMENTS.keys()))
    args = parser.parse_args()
    # canonical order; writeonly2 always last
    to_run = [name for name in EXPERIMENTS
              if not args.experiments or name in args.experiments]

    session_dir = new_session_dir("gaps2")
    log = SessionLog(session_dir, "gaps2")
    print(f"Session: {session_dir}")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        log.log("scan", result="not found")
        log.close()
        return 1
    mfr = {str(k): v.hex() for k, v in (adv.manufacturer_data or {}).items()}
    log.log("found", address=device.address, rssi=adv.rssi, mfr=mfr)
    print(f"Found {device.address} rssi={adv.rssi} mfr={mfr}")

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
