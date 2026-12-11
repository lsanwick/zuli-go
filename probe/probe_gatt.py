#!/usr/bin/env python3
"""Phase 2 probe: enumerate the full GATT topology of a Zuli smartplug.

Lists every service, characteristic (with properties), and descriptor,
reads every readable characteristic, and listens on every notify-capable
characteristic for a few seconds to catch unsolicited events.

Usage:
    python3 tools/probe_gatt.py [--listen SECONDS]
"""
import argparse
import asyncio
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_common import (SessionLog, connect, find_zuli, hexs, new_session_dir)


async def enumerate_gatt(client, log, listen_seconds):
    services = list(client.services)
    log.log("gatt_root", service_count=len(services))

    notify_handlers = {}

    def make_handler(uuid):
        def handler(sender, data):
            log.log("notify", characteristic=str(uuid), data=hexs(data),
                    length=len(data))
            print(f"NOTIFY {uuid}: {hexs(data)}")
        return handler

    for service in services:
        chars = list(service.characteristics)
        log.log("service", uuid=str(service.uuid),
                characteristics=len(chars),
                description=service.description)
        print(f"SERVICE {service.uuid}")
        for char in chars:
            props = list(char.properties)
            log.log("characteristic", service=str(service.uuid),
                    uuid=str(char.uuid), properties=props,
                    handle=char.handle)
            print(f"  CHAR {char.uuid} props={props} handle={char.handle}")
            if "read" in props:
                try:
                    value = await client.read_gatt_char(char.uuid)
                    log.log("char_read", uuid=str(char.uuid), data=hexs(value),
                            length=len(value))
                    print(f"    READ -> {hexs(value)}")
                except Exception as e:
                    log.log("char_read_error", uuid=str(char.uuid), error=str(e))
                    print(f"    READ failed: {e}")
            if "write" in props or "write_without_response" in props:
                log.log("char_writable", uuid=str(char.uuid))
            if "notify" in props or "indicate" in props:
                notify_handlers[str(char.uuid)] = char
                log.log("char_notifiable", uuid=str(char.uuid))

    # Read descriptors of the command pipe and any notifiable characteristics
    for service in services:
        for char in service.characteristics:
            interesting = (str(char.uuid) in notify_handlers)
            try:
                descriptors = await client.get_descriptors(char.uuid)
            except Exception as e:
                log.log("descriptor_error", uuid=str(char.uuid), error=str(e))
                continue
            for desc in descriptors:
                log.log("descriptor", characteristic=str(char.uuid),
                        uuid=str(desc.uuid))
                if interesting or str(desc.uuid) == "00002902-0000-1000-8000-00805f9b34fb":
                    try:
                        value = await client.read_gatt_descriptor(desc.handle)
                        log.log("descriptor_read", uuid=str(desc.uuid),
                                data=hexs(value))
                        print(f"  DESC {desc.uuid} on {char.uuid} -> {hexs(value)}")
                    except Exception as e:
                        log.log("descriptor_read_error", uuid=str(desc.uuid),
                                error=str(e))

    # Subscribe to notifiable characteristics and listen for pushed events
    if notify_handlers and listen_seconds > 0:
        print(f"Listening on {len(notify_handlers)} notifiable characteristic(s) "
              f"for {listen_seconds}s...")
        for uuid, char in notify_handlers.items():
            try:
                await client.start_notify(char, make_handler(uuid))
                log.log("notify_started", uuid=uuid)
            except Exception as e:
                log.log("notify_start_error", uuid=uuid, error=str(e))
        await asyncio.sleep(listen_seconds)
        for uuid, char in notify_handlers.items():
            try:
                await client.stop_notify(char)
            except Exception:
                pass


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--listen", type=float, default=5.0,
                        help="seconds to listen on notify characteristics")
    args = parser.parse_args()

    session_dir = new_session_dir("gatt")
    log = SessionLog(session_dir, "gatt")
    print(f"Session: {session_dir}")

    device, adv = await find_zuli()
    if device is None:
        print("No Zuli smartplug found.")
        return 1

    log.log("found", address=device.address, name=device.name,
            rssi=adv.rssi, service_uuids=list(adv.service_uuids),
            manufacturer_data={str(k): hexs(v) for k, v in adv.manufacturer_data.items()})
    print(f"Found {device.name} at {device.address} (RSSI {adv.rssi})")

    client = await connect(device)
    mtu = getattr(client, "mtu_size", None) or getattr(client, "mtu", None)
    log.log("connected", address=device.address, mtu=mtu)
    print(f"Connected. MTU: {mtu}")

    try:
        await enumerate_gatt(client, log, args.listen)
    finally:
        await client.disconnect()
        log.log("disconnected")
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))