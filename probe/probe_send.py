#!/usr/bin/env python3
"""Send an explicit raw packet to the command pipe and show the response.

Usage:
    python3 tools/probe_send.py 1700          # get mode
    python3 tools/probe_send.py 100  # on at 50% brightness
    python3 tools/probe_send.py --repeat 5 1800
"""
import argparse
import asyncio
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs,
                          new_session_dir, send_command)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packet_hex", help="packet as hex, e.g. '1700'")
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()

    packet = bytearray.fromhex(args.packet_hex.replace(" ", ""))
    session_dir = new_session_dir("send")
    log = SessionLog(session_dir, "send")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1

    client = await connect(device)
    log.log("connected", address=device.address)
    try:
        for i in range(args.repeat):
            try:
                response = await send_command(client, packet)
                log.log("send", request=hexs(packet), response=hexs(response),
                        iteration=i)
                print(f"req={hexs(packet)} resp={hexs(response)}")
            except Exception as e:
                log.log("send_error", request=hexs(packet), error=str(e),
                        iteration=i)
                print(f"req={hexs(packet)} ERROR: {e}")
            await asyncio.sleep(0.05)
    finally:
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))