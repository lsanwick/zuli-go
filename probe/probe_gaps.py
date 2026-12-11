#!/usr/bin/env python3
"""Gap-filling probe for the Zuli smartplug protocol.

Targets the areas left open by probe_deep.py / probe_sweep.py:
  schedules - end-to-end verification of the schedule model (add/get/enable/
              remove/remove-all) reconstructed in zcs.py
  attrs     - attribute get/set round trip (cmd 22/21)
  misc      - cmd 50 (empty response), cmd 19, cmd 12, cmd 58, version/flags
  chars     - writes to the non-pipe writable characteristics
  adv       - manufacturer-data correlation with on/off/brightness state

Usage:
    python3 tools/probe_gaps.py [schedules attrs misc chars adv ...]
"""
import argparse
import asyncio
import sys
import os
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)

SVC_MAIN = "ffffff00-bb13-4e77-8160-18552daf06e1"
CHAR_FLAGS = "ffffff01-bb13-4e77-8160-18552daf06e1"
CHAR_WRITEONLY = "ffffff02-bb13-4e77-8160-18552daf06e1"
CHAR_PIPE = "ffffff03-bb13-4e77-8160-18552daf06e1"
CHAR_STATE = "ffffff04-bb13-4e77-8160-18552daf06e1"
CHAR_SERIAL = "ffffff09-bb13-4e77-8160-18552daf06e1"
SVC_SECOND = "ffffff80-bb13-4e77-8160-18552daf06e1"
CHAR_SECOND = "ffffff81-bb13-4e77-8160-18552daf06e1"

CMD_CLOCK_SET = 8
CMD_CLOCK_GET = 9
CMD_ON = 23
CMD_OFF = 24
CMD_READ = 25
CMD_SCHEDULE_INFO_GET = 48
CMD_SCHEDULE_GET = 49
CMD_SCHEDULE_ENABLE = 50
CMD_SCHEDULE_ADD = 51
CMD_SCHEDULE_REMOVE = 52
CMD_SCHEDULE_REMOVE_ALL = 53
CMD_ATTRIBUTE_SET = 21
CMD_ATTRIBUTE_GET = 22

REMOVE_ALL_CONFIRM = 46140  # from zcs.py, untested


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


async def write_char(client, uuid, data, log, label):
    try:
        await client.write_gatt_char(uuid, data=bytearray(data), response=True)
        log.log("char_write", label=label, uuid=uuid, data=hexs(data))
        print(f"  {label}: wrote {hexs(data)}")
        return True
    except Exception as e:
        log.log("char_write_error", label=label, uuid=uuid, data=hexs(data),
                error=str(e))
        print(f"  {label}: WRITE ERROR {e}")
        return False


async def cmd(client, log, label, packet, note=""):
    try:
        resp = await send_command(client, bytearray(packet))
        log.log("cmd", label=label, request=hexs(packet), response=hexs(resp),
                note=note)
        print(f"  {label}: req={hexs(packet)} resp={hexs(resp)}"
              + (f"  ({note})" if note else ""))
        return resp
    except Exception as e:
        log.log("cmd_error", label=label, request=hexs(packet), error=str(e),
                note=note)
        print(f"  {label}: ERROR {e}")
        return None


async def exp_schedules(client, log):
    print("\n== SCHEDULES ==")
    # 1. Current schedule info
    info = await cmd(client, log, "info before", [CMD_SCHEDULE_INFO_GET, 0])
    pre_count = info[2] if info and len(info) > 2 else None
    print(f"  pre-existing schedule count: {pre_count}")

    # 2. Add a test schedule: ON at 07:30:00, all weekdays
    #    layout (zcs.py): [id, action, 0, 0, hour, min, sec, weekdays,
    #                     enabled, schedule_id]
    test_sched = bytearray([0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0])
    add_pkt = bytearray([CMD_SCHEDULE_ADD]) + test_sched
    await cmd(client, log, "add on@07:30 all-days", add_pkt,
              "zcs.py format, 11 bytes")

    info = await cmd(client, log, "info after add", [CMD_SCHEDULE_INFO_GET, 0])
    post_count = info[2] if info and len(info) > 2 else None
    print(f"  count after add: {post_count}")

    # 3. Get schedules by index (try 0..2)
    for i in range(0, 3):
        await cmd(client, log, f"get schedule idx {i}",
                  [CMD_SCHEDULE_GET, i])

    # 4. Try an OFF schedule variant too, to see id assignment
    off_sched = bytearray([0, 2, 0, 0, 22, 15, 0, 0x7F, 1, 0])
    await cmd(client, log, "add off@22:15 all-days",
              bytearray([CMD_SCHEDULE_ADD]) + off_sched)
    await cmd(client, log, "info after 2nd add", [CMD_SCHEDULE_INFO_GET, 0])
    for i in range(1, 3):
        await cmd(client, log, f"get schedule idx {i}",
                  [CMD_SCHEDULE_GET, i])

    # 5. Enable command - earlier single-byte returned empty response
    for pkt in ([CMD_SCHEDULE_ENABLE, 0], [CMD_SCHEDULE_ENABLE, 1],
                [CMD_SCHEDULE_ENABLE, 0, 1], [CMD_SCHEDULE_ENABLE, 1, 1],
                [CMD_SCHEDULE_ENABLE, 0, 0], [CMD_SCHEDULE_ENABLE, 1, 0]):
        await cmd(client, log, f"enable {hexs(pkt)}", pkt)
        await asyncio.sleep(0.2)

    # 6. Remove the test schedules (anonymous form: action,0,0,h,m,s,weekdays)
    anon_on = bytearray([0, 1, 0, 0, 7, 30, 0, 0x7F])
    anon_off = bytearray([0, 2, 0, 0, 22, 15, 0, 0x7F])
    for label, anon in [("on", anon_on), ("off", anon_off)]:
        pkt = bytearray([CMD_SCHEDULE_REMOVE, 0]) + anon
        await cmd(client, log, f"remove {label}", pkt, "9 bytes, zcs.py form")
    await cmd(client, log, "info after removes", [CMD_SCHEDULE_INFO_GET, 0])

    # 7. Remove-all only if device started with zero schedules
    if pre_count == 0:
        pkt = bytearray([CMD_SCHEDULE_REMOVE_ALL])
        pkt.extend(REMOVE_ALL_CONFIRM.to_bytes(2, "big"))
        await cmd(client, log, "remove-all", pkt,
                  "confirm 46140, device started empty")
        await cmd(client, log, "info after remove-all",
                  [CMD_SCHEDULE_INFO_GET, 0])
    else:
        print("  skipping remove-all: device had pre-existing schedules")
        log.log("schedule_skip", reason="pre-existing schedules")


async def exp_attrs(client, log):
    print("\n== ATTRIBUTES ==")
    await cmd(client, log, "attr get (1 byte)", [CMD_ATTRIBUTE_GET])
    # Earlier: 1-byte worked, 8-byte set accepted with zeros. Explore params.
    for pkt in ([CMD_ATTRIBUTE_GET, 0], [CMD_ATTRIBUTE_GET, 1],
                [CMD_ATTRIBUTE_GET, 2], [CMD_ATTRIBUTE_GET, 3]):
        await cmd(client, log, f"attr get param {pkt[1]}", pkt)
    # Set: replay the bytes that get returns, then vary one byte
    get_resp = await cmd(client, log, "attr get for replay", [CMD_ATTRIBUTE_GET])
    if get_resp and len(get_resp) >= 10:
        payload = get_resp[2:10]
        await cmd(client, log, "attr set replay",
                  bytearray([CMD_ATTRIBUTE_SET]) + payload,
                  "same bytes get returned")
        await cmd(client, log, "attr get after replay", [CMD_ATTRIBUTE_GET])
        # Change first payload byte (0x64=100 -> 0x32=50) and see effect
        varied = bytearray(payload)
        varied[0] = 0x32
        await cmd(client, log, "attr set varied[0]=0x32",
                  bytearray([CMD_ATTRIBUTE_SET]) + varied)
        await cmd(client, log, "attr get after vary", [CMD_ATTRIBUTE_GET])
        # Restore
        await cmd(client, log, "attr set restore",
                  bytearray([CMD_ATTRIBUTE_SET]) + payload)


async def exp_misc(client, log):
    print("\n== MISC COMMANDS ==")
    # cmd 50 empty-response investigation with longer waits
    for pkt in ([CMD_SCHEDULE_ENABLE], [CMD_SCHEDULE_ENABLE, 0],
                [CMD_SCHEDULE_ENABLE, 0, 0, 0]):
        try:
            resp = await send_command(client, bytearray(pkt), timeout=3.0)
            log.log("cmd", label=f"cmd50 {hexs(pkt)} long-timeout",
                    request=hexs(pkt), response=hexs(resp))
            print(f"  cmd50 {hexs(pkt)}: {hexs(resp)}")
        except Exception as e:
            log.log("cmd_error", label=f"cmd50 {hexs(pkt)} long-timeout",
                    request=hexs(pkt), error=str(e))
            print(f"  cmd50 {hexs(pkt)}: {e}")
        await asyncio.sleep(0.3)

    # cmd 19 (5 bytes accepted earlier): vary the last byte
    for last in (0, 1, 2):
        pkt = bytearray([19, 0, 0, 0, 0, last])
        await cmd(client, log, f"cmd19 last={last}", pkt)
        await asyncio.sleep(0.1)

    # cmd 12 (2 bytes accepted): vary second byte
    for b in (0, 1, 2):
        await cmd(client, log, f"cmd12 param {b}", [12, b])

    # cmd 58: single byte returned 3a000019; try params
    for pkt in ([58, 0], [58, 1], [58, 2]):
        await cmd(client, log, f"cmd58 param {pkt[1]}", pkt)

    # Re-read version + flags + network for the manual
    await cmd(client, log, "version read", [6, 0])
    await cmd(client, log, "flags read", [7])
    await cmd(client, log, "network get", [11])
    await cmd(client, log, "clock get", [CMD_CLOCK_GET])

    # State reads for reference
    await cmd(client, log, "state cmd 13", [13])
    await cmd(client, log, "read cmd 25", [CMD_READ])


async def exp_chars(client, log):
    print("\n== CHARACTERISTIC WRITES ==")
    flags_val = await read_char(client, CHAR_FLAGS, log, "flags before")
    # Write the same value back
    if flags_val:
        await write_char(client, CHAR_FLAGS, flags_val, log,
                         "flags write-back")
        await read_char(client, CHAR_FLAGS, log, "flags after write-back")
        # Write a modified value (first byte 07 -> 00)
        varied = bytearray(flags_val)
        varied[0] = 0x00
        await write_char(client, CHAR_FLAGS, varied, log, "flags varied[0]=0")
        await read_char(client, CHAR_FLAGS, log, "flags after vary")
        # Restore
        await write_char(client, CHAR_FLAGS, flags_val, log, "flags restore")

    # ffffff02: write-only pipe? try small writes
    for data in (b"\x00", b"\x01", bytes([CMD_OFF])):
        ok = await write_char(client, CHAR_WRITEONLY, data, log,
                              f"writeonly {hexs(data)}")
        if ok:
            await asyncio.sleep(0.2)
            # check state for effect
            await cmd(client, log, f"state after writeonly {hexs(data)}", [13])

    # ffffff81 (second service): currently 010000000000
    second_val = await read_char(client, CHAR_SECOND, log, "second before")
    if second_val:
        await write_char(client, CHAR_SECOND, second_val, log,
                         "second write-back")
        await read_char(client, CHAR_SECOND, log, "second after write-back")

    # ffffff04 state char: currently 00
    await read_char(client, CHAR_STATE, log, "state char")
    await write_char(client, CHAR_STATE, b"\x00", log, "state write 00")
    await read_char(client, CHAR_STATE, log, "state char after write")


async def exp_adv(client, log):
    print("\n== ADVERTISEMENT CORRELATION ==")
    from bleak import BleakScanner

    collected = []

    def cb(device, adv):
        name = adv.local_name or device.name or ""
        if name == "Zuli Smartplug":
            mfr = adv.manufacturer_data
            collected.append({"rssi": adv.rssi,
                              "mfr": {str(k): v.hex() for k, v in mfr.items()},
                              "svc": [str(s) for s in (adv.service_uuids or [])]})

    async def scan_phase(label, seconds=2.5):
        collected.clear()
        scanner = BleakScanner(detection_callback=cb, scanning_mode="active")
        await scanner.start()
        await asyncio.sleep(seconds)
        await scanner.stop()
        # Deduplicate by mfr payload
        uniq = []
        seen = set()
        for c in collected:
            key = tuple(sorted(c["mfr"].items()))
            if key not in seen:
                seen.add(key)
                uniq.append(c)
        log.log("adv_phase", label=label, frames=len(collected),
                unique=uniq)
        print(f"  {label}: {len(collected)} frames, unique payloads:")
        for u in uniq:
            print(f"    mfr={u['mfr']} rssi={u['rssi']}")
        return uniq

    await scan_phase("initial")
    await cmd(client, log, "off before adv", [CMD_OFF])
    await scan_phase("after OFF")
    await cmd(client, log, "on 50 before adv",
              [CMD_ON, 0, 0, 0, 0, 50, 0, 0, 0])
    await scan_phase("after ON@50")
    await cmd(client, log, "on 100 before adv",
              [CMD_ON, 0, 0, 0, 0, 100, 0, 0, 0])
    await scan_phase("after ON@100")
    await cmd(client, log, "off end", [CMD_OFF])


EXPERIMENTS = {
    "schedules": exp_schedules,
    "attrs": exp_attrs,
    "misc": exp_misc,
    "chars": exp_chars,
    "adv": exp_adv,
}


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("experiments", nargs="*",
                        choices=list(EXPERIMENTS.keys()),
                        help="experiments to run (default: all)")
    args = parser.parse_args()
    to_run = args.experiments or list(EXPERIMENTS.keys())

    session_dir = new_session_dir("gaps")
    log = SessionLog(session_dir, "gaps")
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
        # Leave the plug in a benign state: appliance mode, off
        try:
            await send_command(client, bytearray([16, 0]))   # mode appliance
            await send_command(client, bytearray([CMD_OFF, 0, 0, 0]))
        except Exception:
            pass
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))