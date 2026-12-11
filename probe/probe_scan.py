#!/usr/bin/env python3
"""Phase 1 probe: capture Zuli smartplug advertisement traffic.

Records advertisement frames for a duration and logs name, RSSI, service
UUIDs, manufacturer data, and service data. Useful for determining the
advertising interval and whether payloads change over time.

Usage:
    python3 tools/probe_scan.py [--seconds 30]
"""
import argparse
import asyncio
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import SessionLog, hexs, new_session_dir
from bleak import BleakScanner


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=float, default=30.0)
    args = parser.parse_args()

    session_dir = new_session_dir("scan")
    log = SessionLog(session_dir, "scan")
    print(f"Session: {session_dir}")

    frames = []
    zuli_frames = []

    def cb(device, adv):
        rec = {
            "address": device.address,
            "name": device.name or adv.local_name,
            "rssi": adv.rssi,
            "service_uuids": list(adv.service_uuids),
            "manufacturer_data": {str(k): hexs(v)
                                  for k, v in adv.manufacturer_data.items()},
            "service_data": {str(k): hexs(v)
                             for k, v in adv.service_data.items()},
            "tx_power": adv.tx_power,
        }
        frames.append(rec)
        is_zuli = (adv.local_name or "") == "Zuli Smartplug" or \
                  (device.name or "") == "Zuli Smartplug"
        if is_zuli:
            zuli_frames.append((adv.rssi, rec))
            log.log("frame", **rec)

    scanner = BleakScanner(detection_callback=cb, scanning_mode="active")
    await scanner.start()
    print(f"Scanning for {args.seconds}s...")
    await asyncio.sleep(args.seconds)
    await scanner.stop()

    log.log("summary", total_frames=len(frames), zuli_frames=len(zuli_frames),
            unique_devices=len({f["address"] for f in frames}))
    print(f"Total frames: {len(frames)}; Zuli frames: {len(zuli_frames)}; "
          f"unique devices: {len({f['address'] for f in frames})}")
    if zuli_frames:
        rssi_values = [r for r, _ in zuli_frames]
        print(f"Zuli RSSI min/avg/max: {min(rssi_values)} / "
              f"{sum(rssi_values)/len(rssi_values):.1f} / {max(rssi_values)}")
        print(f"Sample Zuli frame: {zuli_frames[-1][1]}")
    log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))