#!/usr/bin/env python3
"""Phase 3 probe: sweep single-byte commands 0-255 against the command pipe.

For each command code, sends [code] and logs the response. Responses with
status 15 (bad length) are expected for most codes; anything else is a
signal that the command exists. Destructive commands are skipped by default.

Usage:
    python3 tools/probe_sweep.py [--start N] [--end N] [--include-destructive]
"""
import argparse
import asyncio
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (DESTRUCTIVE_COMMANDS, SessionLog, connect,
                          find_zuli, hexs, new_session_dir, send_command)

STATUS_NAMES = {
    0: "success", 5: "busy", 6: "invalid_param", 9: "already_set",
    15: "bad_length",
}


async def sweep(client, log, start, end, include_destructive, delay):
    results = []
    for code in range(start, end + 1):
        if code in DESTRUCTIVE_COMMANDS and not include_destructive:
            log.log("skipped", command=code, reason="destructive")
            continue
        packet = bytearray([code])
        try:
            response = await send_command(client, packet)
            status = response[1] if len(response) >= 2 else None
            status_name = STATUS_NAMES.get(status, f"unknown({status})")
            interesting = status != 15
            log.log("sweep", command=code, request=hexs(packet),
                    response=hexs(response), status=status,
                    status_name=status_name, interesting=interesting)
            marker = " <== INTERESTING" if interesting else ""
            print(f"[{code:3d}] req={hexs(packet)} resp={hexs(response)} "
                  f"status={status_name}{marker}")
            results.append((code, hexs(response), status))
        except Exception as e:
            log.log("sweep_error", command=code, error=str(e))
            print(f"[{code:3d}] ERROR: {e}")
        await asyncio.sleep(delay)
    return results


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--end", type=int, default=255)
    parser.add_argument("--include-destructive", action="store_true",
                        help="also send known destructive command bytes")
    parser.add_argument("--delay", type=float, default=0.05,
                        help="seconds between commands")
    args = parser.parse_args()

    session_dir = new_session_dir("sweep")
    log = SessionLog(session_dir, "sweep")
    print(f"Session: {session_dir}")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1

    client = await connect(device)
    log.log("connected", address=device.address)
    print(f"Connected to {device.address}; sweeping {args.start}..{args.end}")

    try:
        results = await sweep(client, log, args.start, args.end,
                              args.include_destructive, args.delay)
        interesting = [r for r in results if r[2] != 15]
        print(f"\nSweep complete: {len(results)} commands sent, "
              f"{len(interesting)} non-bad-length responses:")
        for code, resp, status in interesting:
            print(f"  [{code:3d}] status={STATUS_NAMES.get(status, status)} "
                  f"resp={resp}")
    finally:
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))