#!/usr/bin/env python3
"""Phase 4 probe: characterize one command's parameter space.

Modes:
  lengths  - send [cmd] + zero padding for total lengths 1..N, find where
             the bad-length (15) status boundary lies.
  byte2    - hold total length fixed, sweep the second byte 0..255.
  packet   - send an explicit hex packet (repeatable).

Usage:
    python3 tools/probe_params.py --command 6 --mode lengths --max-length 16
    python3 tools/probe_params.py --command 16 --mode byte2 --length 2
    python3 tools/probe_params.py --packet 1700
"""
import argparse
import asyncio
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)


async def run_mode(client, log, args):
    if args.mode == "lengths":
        cmd = args.command
        for length in range(1, args.max_length + 1):
            packet = bytearray([cmd]) + bytearray([0] * (length - 1))
            try:
                response = await send_command(client, packet)
                status = response[1] if len(response) >= 2 else None
                log.log("length_probe", command=cmd, length=length,
                        request=hexs(packet), response=hexs(response),
                        status=status)
                print(f"len={length:2d} req={hexs(packet)} "
                      f"resp={hexs(response)} status={status}")
            except Exception as e:
                log.log("length_probe_error", command=cmd, length=length,
                        error=str(e))
                print(f"len={length:2d} ERROR: {e}")
            await asyncio.sleep(0.05)
    elif args.mode == "byte2":
        cmd = args.command
        for b2 in range(args.byte2_start, args.byte2_end + 1):
            packet = bytearray([cmd, b2]) + bytearray([0] * (args.length - 2))
            try:
                response = await send_command(client, packet)
                status = response[1] if len(response) >= 2 else None
                log.log("byte2_probe", command=cmd, byte2=b2,
                        request=hexs(packet), response=hexs(response),
                        status=status)
                print(f"b2={b2:3d} req={hexs(packet)} "
                      f"resp={hexs(response)} status={status}")
            except Exception as e:
                log.log("byte2_probe_error", command=cmd, byte2=b2,
                        error=str(e))
                print(f"b2={b2:3d} ERROR: {e}")
            await asyncio.sleep(0.05)
    elif args.mode == "packet":
        for hex_packet in args.packet:
            packet = bytearray.fromhex(hex_packet.replace(" ", ""))
            try:
                response = await send_command(client, packet)
                log.log("packet_probe", request=hexs(packet),
                        response=hexs(response))
                print(f"req={hexs(packet)} resp={hexs(response)}")
            except Exception as e:
                log.log("packet_probe_error", request=hexs(packet),
                        error=str(e))
                print(f"req={hexs(packet)} ERROR: {e}")
            await asyncio.sleep(0.05)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", type=int, help="command byte to probe")
    parser.add_argument("--mode", choices=["lengths", "byte2", "packet"],
                        default="lengths")
    parser.add_argument("--max-length", type=int, default=16)
    parser.add_argument("--length", type=int, default=2,
                        help="fixed packet length for byte2 mode")
    parser.add_argument("--byte2-start", type=int, default=0)
    parser.add_argument("--byte2-end", type=int, default=255)
    parser.add_argument("--packet", action="append",
                        help="hex packet for packet mode (repeatable)")
    args = parser.parse_args()

    if args.mode in ("lengths", "byte2") and args.command is None:
        parser.error("--command is required for lengths/byte2 modes")
    if args.mode == "packet" and not args.packet:
        parser.error("--packet is required for packet mode")

    session_dir = new_session_dir("params")
    log = SessionLog(session_dir, "params")
    print(f"Session: {session_dir}")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1

    client = await connect(device)
    log.log("connected", address=device.address)
    try:
        await run_mode(client, log, args)
    finally:
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))