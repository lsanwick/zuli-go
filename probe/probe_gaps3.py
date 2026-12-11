#!/usr/bin/env python3
"""Gap probe #3: resolve open items from docs/protocol.md §5.

  flagsmode  - cmd 0x07 + ffffff01 char in appliance vs dimmable mode
  power20    - cmd 0x20 repeated reads: rapid-fire, spaced, across states
  attrbyte   - mutate each attribute payload byte 1-6, watch all readouts
  infofit    - systematic single-record schedule-content -> info tail pairs
  enable32   - cmd 0x32 final verdict (subscribe, delays, state reads)

Usage:
    venv/bin/python tools/probe_gaps3.py [flagsmode power20 attrbyte infofit enable32]
"""
import argparse
import asyncio
import os
import sys
import time
from collections import OrderedDict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)
from probe_gaps import cmd, read_char

CHAR_FLAGS = "ffffff01-bb13-4e77-8160-18552daf06e1"
CHAR_STATE = "ffffff04-bb13-4e77-8160-18552daf06e1"
REMOVE_ALL = [53, 0xB4, 0x3C]
ATTR_ORIG = [0x64, 0x80, 0x00, 0xFA, 0x80, 0x00, 0xFA]


async def exp_flagsmode(client, log):
    print("\n== FLAGS vs MODE ==")
    for mode, label in [(0, "appliance"), (1, "dimmable")]:
        await cmd(client, log, f"set mode {label}", [16, mode])
        await asyncio.sleep(0.3)
        await cmd(client, log, f"flags {label}", [7])
        await read_char(client, CHAR_FLAGS, log, f"char01 {label}")
        await cmd(client, log, f"mode get {label}", [17, 0])
    await cmd(client, log, "set mode appliance", [16, 0])


async def exp_power20(client, log):
    print("\n== CMD 0x20 TAILS ==")

    async def reads(label, n, spacing):
        for i in range(n):
            await cmd(client, log, f"{label} #{i}", [32])
            if spacing:
                await asyncio.sleep(spacing)

    await cmd(client, log, "mode appliance", [16, 0])
    await cmd(client, log, "off", [24, 0, 0, 0])
    await asyncio.sleep(0.2)
    await reads("off rapid", 6, 0.15)
    await reads("off spaced", 4, 3.0)
    await cmd(client, log, "on100", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await reads("on100", 6, 1.0)
    await cmd(client, log, "mode dimmable", [16, 1])
    await reads("dimm-on100", 4, 1.0)
    await cmd(client, log, "off", [24, 0, 0, 0])
    await reads("dimm-off", 3, 1.0)
    # long observation with a real load plugged in: does anything accumulate?
    await cmd(client, log, "on100 load", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    print("  observing 0x20 under load for 90 s ...")
    for i in range(10):
        r = await cmd(client, log, f"load {i} t+{i*10}s", [32])
        await asyncio.sleep(10)
    await cmd(client, log, "off under load", [24, 0, 0, 0])
    await reads("post-load off", 3, 2.0)
    await cmd(client, log, "mode appliance", [16, 0])


async def exp_attrbyte(client, log):
    print("\n== ATTR BYTE EFFECTS ==")

    async def readouts(label):
        await cmd(client, log, f"{label}/16", [22])
        await cmd(client, log, f"{label}/14", [20])
        await cmd(client, log, f"{label}/07", [7])
        await cmd(client, log, f"{label}/20", [32])
        await cmd(client, log, f"{label}/0d", [13])
        await read_char(client, CHAR_STATE, log, f"{label}/04")

    await cmd(client, log, "on100", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await readouts("baseline")
    for i in range(1, 7):
        mutated = list(ATTR_ORIG)
        mutated[i] = (mutated[i] + 0x11) & 0xFF
        pkt = [21] + mutated
        await cmd(client, log, f"set byte{i}={mutated[i]:02x}", pkt)
        await readouts(f"byte{i}={mutated[i]:02x}")
        await cmd(client, log, f"restore byte{i}", [21] + ATTR_ORIG)
    await cmd(client, log, "final attr get", [22])


async def exp_infofit(client, log):
    print("\n== INFO TAIL FITTING DATA ==")

    async def one(label, rec):
        await cmd(client, log, f"{label} remove-all", REMOVE_ALL)
        await cmd(client, log, f"{label} add", [51] + list(rec))
        g = await cmd(client, log, f"{label} info", [48, 0])
        # gen byte check
        await cmd(client, log, f"{label} info2", [48, 0])

    base = [0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0]
    await one("base", base)
    for val in (2, 3):
        r = list(base); r[1] = val
        await one(f"action={val}", r)
    for hh in (0, 1, 23, 12):
        r = list(base); r[4] = hh
        await one(f"hh={hh}", r)
    for mm in (0, 1, 15, 59, 31):
        r = list(base); r[5] = mm
        await one(f"mm={mm}", r)
    for ss in (1, 30, 59):
        r = list(base); r[6] = ss
        await one(f"ss={ss}", r)
    for wd in (0x01, 0x02, 0x7E, 0x00):
        r = list(base); r[7] = wd
        await one(f"wd={wd:02x}", r)
    for en in (0,):
        r = list(base); r[8] = en
        await one(f"enabled={en}", r)
    for idv in (1, 2):
        r = list(base); r[0] = idv
        await one(f"id={idv}", r)
    # generation counter behaviour: 5 successive changes
    await cmd(client, log, "gen remove-all", REMOVE_ALL)
    for i in range(5):
        await cmd(client, log, f"gen add {i}", [51] + list(base))
        await cmd(client, log, f"gen info {i}", [48, 0])
        await cmd(client, log, f"gen remove {i}", [52, 0] + base[1:8])
    await cmd(client, log, "infofit final", REMOVE_ALL)


async def exp_enable32(client, log):
    print("\n== CMD 0x32 VERDICT ==")
    rec = [0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0]
    await cmd(client, log, "remove-all", REMOVE_ALL)
    await cmd(client, log, "add enabled=1", [51] + rec)
    # try subscribing to notifications on every readable char
    try:
        for uuid in (CHAR_FLAGS, CHAR_STATE,
                     "ffffff03-bb13-4e77-8160-18552daf06e1"):
            await client.start_notify(uuid, lambda _h, d: print("  NOTIFY", hexs(d)))
        print("  subscribed")
    except Exception as e:
        log.log("notify_error", error=str(e))
        print(f"  subscribe failed: {e}")
    for pkt in ([50, 1], [50, 0], [50, 1, 1], [50] + rec):
        await cmd(client, log, f"32 {hexs(pkt)}", pkt)
        await asyncio.sleep(1.0)
        await cmd(client, log, f"get1 {hexs(pkt)}", [49, 1])
        try:
            st = await client.read_gatt_char(CHAR_STATE)
            log.log("char_read", label=f"state04 {hexs(pkt)}", response=hexs(st))
            print(f"  state04: {hexs(st)}")
        except Exception as e:
            print(f"  state04 read failed: {e}")
    try:
        await client.stop_notify(CHAR_FLAGS)
        await client.stop_notify(CHAR_STATE)
        await client.stop_notify("ffffff03-bb13-4e77-8160-18552daf06e1")
    except Exception:
        pass
    await cmd(client, log, "enable32 cleanup", REMOVE_ALL)
    await cmd(client, log, "mode appliance", [16, 0])
    await cmd(client, log, "off", [24, 0, 0, 0])


async def exp_pwrsweep(client, log):
    print("\n== POWER SWEEP (load connected) ==")
    await cmd(client, log, "mode dimmable", [16, 1])
    for b in (10, 25, 50, 75, 100):
        await cmd(client, log, f"on@{b}", [23, 0, 0, 0, 0, b, 0, 0, 0])
        await asyncio.sleep(2)
        for i in range(4):
            await cmd(client, log, f"@{b} #{i}", [32])
            await asyncio.sleep(1.5)
    # sustained: does any field accumulate over 2 min at 100 %?
    print("  sustained 2 min @100 ...")
    for i in range(12):
        await cmd(client, log, f"sustain {i}", [32])
        await asyncio.sleep(10)
    await cmd(client, log, "off", [24, 0, 0, 0])
    await asyncio.sleep(1)
    await cmd(client, log, "off read", [32])
    await cmd(client, log, "mode appliance", [16, 0])


async def exp_energy(client, log):
    print("\n== ENERGY CMDS 0x21-0x24 (from byerlyb20/zuli repo) ==")
    await cmd(client, log, "mode dimmable", [16, 1])
    await cmd(client, log, "on100 load", [23, 0, 0, 0, 0, 100, 0, 0, 0])
    await asyncio.sleep(3)
    for pkt, label in [([33, 0], "energy info"),
                       ([34], "energy accum bare"),
                       ([34, 0], "energy accum 0"),
                       ([35, 0, 0], "latch id 0"),
                       ([35, 0, 1], "latch id 1")]:
        await cmd(client, log, label, pkt)
    # run 60 s more to see if accum/latch changes
    await asyncio.sleep(60)
    for pkt, label in [([33, 0], "energy info +60s"),
                       ([34, 0], "energy accum +60s"),
                       ([35, 0, 0], "latch id 0 +60s")]:
        await cmd(client, log, label, pkt)
    await cmd(client, log, "off", [24, 0, 0, 0])
    await cmd(client, log, "energy info off", [33, 0])
    await cmd(client, log, "energy accum off", [34, 0])
    # undocumented extras from the repo
    for pkt, label in [([10, 0], "network get"),
                       ([11, 0], "network get2"),
                       ([80, 0], "default output get"),
                       ([81, 0], "default output get2"),
                       ([126], "bookmark"),
                       ([127], "batch bare")]:
        await cmd(client, log, label, pkt)
    await cmd(client, log, "mode appliance", [16, 0])


EXPERIMENTS = OrderedDict([
    ("flagsmode", exp_flagsmode),
    ("power20", exp_power20),
    ("pwrsweep", exp_pwrsweep),
    ("energy", exp_energy),
    ("attrbyte", exp_attrbyte),
    ("infofit", exp_infofit),
    ("enable32", exp_enable32),
])


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("experiments", nargs="*", choices=list(EXPERIMENTS))
    args = parser.parse_args()
    to_run = [n for n in EXPERIMENTS if not args.experiments or n in args.experiments]

    session_dir = new_session_dir("gaps3")
    log = SessionLog(session_dir, "gaps3")
    print(f"Session: {session_dir}")
    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1
    log.log("found", address=device.address)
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
