"""Shared helpers for Zuli smartplug probing scripts.

Every probe script writes machine-readable JSONL records into
probe_results/<session>/ so findings can be analyzed after the fact and
cited in the protocol manual.
"""
import asyncio
import json
import os
from datetime import datetime

from bleak import BleakClient, BleakScanner

ZULI_NAME = "Zuli Smartplug"
COMMAND_PIPE = "ffffff03-bb13-4e77-8160-18552daf06e1"
ADVERTISED_SERVICE = "8aca2bce-bb13-4e77-8160-18552daf06e1"

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESULTS_DIR = os.path.join(PROJECT_ROOT, "probe_results")

# Commands that are known or suspected to be destructive. The sweep skips
# these unless --include-destructive is given. Reset (2) requires a magic
# confirmation suffix to actually fire, but we still exclude it by default.
DESTRUCTIVE_COMMANDS = {2}  # CMD_RESET (factory reset)

DEFAULT_RESPONSE_TIMEOUT = 2.0


def new_session_dir(name: str) -> str:
    ts = datetime.now().strftime("%Y%m%d-%H%M%S")
    session_dir = os.path.join(RESULTS_DIR, f"{ts}-{name}")
    os.makedirs(session_dir, exist_ok=True)
    return session_dir


class SessionLog:
    """Append-only JSONL logger for one probe phase."""

    def __init__(self, session_dir: str, phase: str):
        self.path = os.path.join(session_dir, f"{phase}.jsonl")
        self._f = open(self.path, "a")

    def log(self, event: str, **fields):
        rec = {"ts": datetime.now().isoformat(timespec="milliseconds"),
               "event": event}
        rec.update(fields)
        self._f.write(json.dumps(rec, default=str) + "\n")
        self._f.flush()

    def close(self):
        self._f.close()


async def find_zuli(timeout: float = 20.0):
    """Scan for a Zuli smartplug. Returns (device, advertisement_data) or
    (None, None) on timeout."""
    found = asyncio.Event()
    result = {}

    def cb(device, adv):
        if (adv.local_name or "") == ZULI_NAME or (device.name or "") == ZULI_NAME:
            result["device"] = device
            result["adv"] = adv
            found.set()

    scanner = BleakScanner(detection_callback=cb, scanning_mode="active")
    await scanner.start()
    try:
        await asyncio.wait_for(found.wait(), timeout)
    except asyncio.TimeoutError:
        await scanner.stop()
        return None, None
    await scanner.stop()
    return result["device"], result["adv"]


async def connect(device):
    client = BleakClient(device)
    await client.connect()
    return client


async def send_command(client: BleakClient, packet, timeout: float = DEFAULT_RESPONSE_TIMEOUT):
    """Write a packet to the command pipe and read the response back."""
    await asyncio.wait_for(
        client.write_gatt_char(COMMAND_PIPE, data=bytearray(packet), response=True),
        timeout)
    return await asyncio.wait_for(
        client.read_gatt_char(COMMAND_PIPE), timeout)


def hexs(data) -> str:
    return bytes(data).hex()