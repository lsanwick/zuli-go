#!/usr/bin/env python3
"""Gap probe #4: chase opcodes the firmware *recognises* and attr constraints.

  netlen   - cmd 0x0a/0x0b returned 0x0f (BAD_LENGTH): known opcode, wrong
             length. Sweep payload lengths 0..16 with zero-filled payloads and
             a few plausible contents.
  attrev   - attr payload bytes at index 1 and 4 (both 0x80) rejected 0x91
             with status 0x02. Sweep values to find the constraint. Index 0
             (0x64) was never mutated.

Usage:
    venv/bin/python tools/probe_gaps4.py [netlen attrev]
"""
import argparse
import asyncio
import os
import sys
from collections import OrderedDict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import new_session_dir
from probe_gaps import cmd

ATTR_ORIG = [0x64, 0x80, 0x00, 0xFA, 0x80, 0x00, 0xFA]


async def exp_netlen(client, log):
    print("\n== NETWORK 0x0a/0x0b LENGTH SWEEP ==")
    for op in (0x0A, 0x0B):
        for n in range(0, 17):
            await cmd(client, log, f"{op:02x} len{n}", [op] + [0] * n)
        # a few plausible contents (SSID-ish / IP-ish)
        for extra, label in [([0x0C] + list(b"ZuliNet"), "ssid-ish"),
                             ([4] + [192, 168, 1, 1], "ip-ish"),
                             ([1, 2, 3, 4], "4b"),
                             ([2, 8], "2b")]:
            await cmd(client, log, f"{op:02x} {label}", [op] + extra)


async def exp_attrev(client, log):
    print("\n== ATTR CONSTRAINED BYTE SWEEP ==")
    try:
        for i in (0, 1, 4):
            for v in (0x00, 0x01, 0x7F, 0x81, 0xFF):
                if v == ATTR_ORIG[i]:
                    continue
                pkt = [21] + list(ATTR_ORIG)
                pkt[1 + i] = v
                await cmd(client, log, f"attr[{i}]={v:02x}", pkt)
                g = await cmd(client, log, f"  verify[{i}]", [22])
            await cmd(client, log, f"restore[{i}]", [21] + ATTR_ORIG)
        # wrong-length sets, for completeness
        for n in range(1, 8):
            await cmd(client, log, f"set len{n}", [21] + ATTR_ORIG[:n])
        await cmd(client, log, "final attr", [22])
    finally:
        await cmd(client, log, "restore attr", [21] + ATTR_ORIG)


EXPERIMENTS = OrderedDict([
    ("netlen", exp_netlen),
    ("attrev", exp_attrev),
])


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("experiments", nargs="*", choices=list(EXPERIMENTS))
    args = ap.parse_args()
    names = args.experiments or list(EXPERIMENTS)

    from probe_common import connect, find_zuli
    device = await find_zuli()
    client, log = await connect(device, new_session_dir("gaps4"))
    try:
        for name in names:
            print(f"\n######## {name} ########")
            await EXPERIMENTS[name](client, log)
    finally:
        await cmd(client, log, "mode appliance", [16, 0])
        await cmd(client, log, "off", [24, 0, 0, 0])
        log.close()
        await client.disconnect()


if __name__ == "__main__":
    asyncio.run(main())
