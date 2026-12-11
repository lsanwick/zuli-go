#!/usr/bin/env python3
"""Fit the schedule-info trailing 16-bit value against the infofit dataset.

Each sample: (record bytes, tail hi, tail lo) for a single stored schedule
added right after remove-all. Try CRC-16 with the full parameter space over
several message layouts (record alone, count+record, count+record+zero
padding, etc., both byte orders of the tail).
"""
import itertools

# record layout: [id, action, 00, 00, hh, mm, ss, weekdays, enabled, 00]
BASE = [0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0]

def rec(**kw):
    r = list(BASE)
    idx = dict(id=0, action=1, hh=4, mm=5, ss=6, wd=7, en=8)
    for k, v in kw.items():
        r[idx[k]] = v
    return r

SAMPLES = [
    (rec(), 0x3D, 0xD9),
    (rec(action=2), 0xF2, 0x7C),
    (rec(hh=0), 0xFA, 0xC1),
    (rec(hh=1), 0xBD, 0x12),
    (rec(hh=0x17), 0x00, 0x6D),
    (rec(hh=0x0C), 0xEB, 0x76),
    (rec(mm=0), 0x38, 0x2A),
    (rec(mm=1), 0x80, 0x4B),
    (rec(mm=0x0F), 0xB2, 0xC3),
    (rec(mm=0x3B), 0x2A, 0x88),
    (rec(mm=0x1F), 0x85, 0xB8),
    (rec(ss=1), 0x78, 0x79),
    (rec(ss=0x1E), 0xA7, 0xFE),
    (rec(ss=0x3B), 0xD1, 0xF7),
    (rec(wd=0x01), 0xEF, 0xF7),
    (rec(wd=0x02), 0x01, 0x25),
    (rec(wd=0x7E), 0x97, 0x88),
    (rec(en=0), 0x95, 0xFD),
    (rec(id=1), 0x93, 0x25),
    (rec(id=2), 0x70, 0x00),
]

POLYS = [0x8005, 0x1021, 0x3D65, 0x8408, 0x0589, 0xC867, 0x8BB7,
         0x1DCF, 0x755B, 0x2F39, 0x2F2E, 0x8D95, 0x102B, 0x5935]
INITS = [0x0000, 0xFFFF, 0x1D0F, 0xC6C6, 0x89EC, 0x800D, 0xB2AA,
         0x5555, 0x00FF, 0xFF00, 0x0F0F, 0xF0F0, 0x0100, 0x0001]


def crc16(data, poly, init, refin, refout, xorout):
    crc = init
    for byte in data:
        if refin:
            b = int(f"{byte:08b}"[::-1], 2)
        else:
            b = byte
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ poly) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    if refout:
        crc = int(f"{crc:016b}"[::-1], 2)
    return crc ^ xorout


def layouts(r):
    """Yield (name, message bytes) candidates for record r."""
    yield "rec", bytes(r)
    yield "rec[1:8]", bytes(r[1:8])
    yield "cnt+rec", bytes([1]) + bytes(r)
    yield "rec+cnt", bytes(r) + bytes([1])
    for k in range(1, 23):
        yield f"cnt+rec+z{k}", bytes([1]) + bytes(r) + bytes(k)
        yield f"rec+cnt+z{k}", bytes(r) + bytes([1]) + bytes(k)
        yield f"cnt+rec+ff{k}", bytes([1]) + bytes(r) + bytes([0xFF] * k)
    # count as u16 BE
    yield "cnt16+rec", b"\x00\x01" + bytes(r)
    for k in (0, 8, 9, 10):
        yield f"cnt16+rec+z{k}", b"\x00\x01" + bytes(r) + bytes(k)
    # generation byte variants (gen == 1 for all these samples)
    yield "gen+cnt+rec", b"\x01\x01" + bytes(r)
    yield "cnt+gen+rec", bytes([1, 1]) + bytes(r)
    yield "gen+rec", b"\x01" + bytes(r)
    yield "rec+gen", bytes(r) + b"\x01"
    yield "gen+cnt+rec+z1", b"\x01\x01" + bytes(r) + b"\x00"
    # time as u16 (hh:mm packed), and seconds-included variants
    packed = bytes([r[0], r[1], 0, 0, (r[4] << 4) | (r[5] >> 2) if False else r[4], r[5], r[6]])
    yield "cnt+rec7", bytes([1]) + packed
    yield "cnt+rec6", bytes([1]) + bytes(r[1:7])
    yield "cnt+rec7+en", bytes([1]) + bytes([r[1], r[4], r[5], r[6], r[7], r[8]])
    # trailing-zero-padded to 16-byte flash word
    yield "cnt+rec+pad16", (bytes([1]) + bytes(r)).ljust(16, b"\x00")
    yield "rec+pad16", bytes(r).ljust(16, b"\x00")
    yield "rec+pad12", bytes(r).ljust(12, b"\x00")


def main():
    layout_names = [n for n, _ in layouts(SAMPLES[0][0])]
    hits = []
    for poly, init, refin, refout, xorout, lname in itertools.product(
            POLYS, INITS, (False, True), (False, True), (0x0000, 0xFFFF),
            layout_names):
        ok = True
        for r, hi, lo in SAMPLES:
            msg = dict(layouts(r))[lname]
            v = crc16(msg, poly, init, refin, refout, xorout)
            if not (v == (hi << 8 | lo) or v == (lo << 8 | hi)):
                ok = False
                break
        if ok:
            hits.append((poly, init, refin, refout, xorout, lname))
    if hits:
        for h in hits:
            print("MATCH:", f"poly=0x{h[0]:04x} init=0x{h[1]:04x} "
                  f"refin={h[2]} refout={h[3]} xorout=0x{h[4]:04x} layout={h[5]}")
    else:
        print("no CRC-16 variant fits")

    # Also: is tail a simple sum/xor of record bytes?
    import functools
    for name, fn in [
        ("xor all", lambda r: functools.reduce(lambda a, b: a ^ b, r, 0)),
        ("sum&ff", lambda r: sum(r) & 0xFF),
    ]:
        vals = {(fn(r) << 8 | fn(r)) for r, _, _ in SAMPLES}
        print(f"{name}: distinct outputs {len(vals)} (need 20)")


if __name__ == "__main__":
    main()
