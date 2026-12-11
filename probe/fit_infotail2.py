#!/usr/bin/env python3
"""Wide brute-force for the schedule-info 16-bit tail.

Layouts now include the literal info-response fields (30 00 / count / max /
gen) in front of the record, plus header-only and record-only variants.
Hash families: CRC-16 (wide space), CRC-32 truncated, FNV-1/1a, DJB2, SDBM,
Fletcher-16, Adler-16, multiplicative one-at-a-time (crc*p+b), sum variants.
"""
import itertools

BASE = [0, 1, 0, 0, 7, 30, 0, 0x7F, 1, 0]
IDX = dict(id=0, action=1, hh=4, mm=5, ss=6, wd=7, en=8)

def rec(**kw):
    r = list(BASE)
    for k, v in kw.items():
        r[IDX[k]] = v
    return r

S = [
    (rec(), 0x3D, 0xD9), (rec(action=2), 0xF2, 0x7C),
    (rec(hh=0), 0xFA, 0xC1), (rec(hh=1), 0xBD, 0x12),
    (rec(hh=0x17), 0x00, 0x6D), (rec(hh=0x0C), 0xEB, 0x76),
    (rec(mm=0), 0x38, 0x2A), (rec(mm=1), 0x80, 0x4B),
    (rec(mm=0x0F), 0xB2, 0xC3), (rec(mm=0x3B), 0x2A, 0x88),
    (rec(mm=0x1F), 0x85, 0xB8), (rec(ss=1), 0x78, 0x79),
    (rec(ss=0x1E), 0xA7, 0xFE), (rec(ss=0x3B), 0xD1, 0xF7),
    (rec(wd=0x01), 0xEF, 0xF7), (rec(wd=0x02), 0x01, 0x25),
    (rec(wd=0x7E), 0x97, 0x88), (rec(en=0), 0x95, 0xFD),
    (rec(id=1), 0x93, 0x25), (rec(id=2), 0x70, 0x00),
]

def layouts(r):
    cnt = b"\x01"
    yield "rec", bytes(r)
    yield "cnt+rec", cnt + bytes(r)
    yield "cnt+gen+rec", b"\x01\x01" + bytes(r)
    yield "cnt+max+rec", cnt + b"\x0a" + bytes(r)
    yield "cnt+max+gen+rec", cnt + b"\x0a\x01" + bytes(r)
    yield "hdr+cnt+max+gen+rec", b"\x30\x00" + cnt + b"\x0a\x01" + bytes(r)
    yield "hdr+cnt+rec", b"\x30\x00" + cnt + bytes(r)
    yield "cnt+rec+hdr00", cnt + bytes(r) + b"\x00\x00"
    yield "rec+0100", bytes(r) + b"\x01\x00"
    yield "rec+0001", bytes(r) + b"\x00\x01"
    yield "cnt+rec+z1", cnt + bytes(r) + b"\x00"
    yield "cnt+rec+ff1", cnt + bytes(r) + b"\xff"
    yield "cnt+rec+z2", cnt + bytes(r) + b"\x00\x00"
    for k in (4, 8, 12, 16):
        yield f"cnt+rec+pad{k}", (cnt + bytes(r)).ljust(k + 1, b"\x00")
        yield f"cnt+rec+ff{k}", cnt + bytes(r) + b"\xff" * k

LAYOUT_NAMES = [n for n, _ in layouts(S[0][0])]
M16 = 0xFFFF

# ---- CRC-16 family (same wide space as before, kept for completeness) ----
POLYS = [0x8005, 0x1021, 0x3D65, 0x8408, 0x0589, 0xC867, 0x8BB7,
         0x1DCF, 0x755B, 0x2F39, 0x2F2E, 0x8D95, 0x102B, 0x5935,
         0xA001, 0x8408, 0x3D65]
INITS = [0x0000, 0xFFFF, 0x1D0F, 0xC6C6, 0x89EC, 0x800D, 0xB2AA,
         0x5555, 0x00FF, 0xFF00, 0x0F0F, 0xF0F0, 0x0100, 0x0001,
         0xA5A5, 0x5A5A, 0x1234, 0xABCD]

def crc16(data, poly, init, refin, refout, xorout):
    crc = init
    for byte in data:
        b = int(f"{byte:08b}"[::-1], 2) if refin else byte
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ poly) & M16 if crc & 0x8000 else (crc << 1) & M16
    if refout:
        crc = int(f"{crc:016b}"[::-1], 2)
    return crc ^ xorout

# ---- CRC-32 truncated ----
def crc32(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF

def crc32_refin(data):
    crc = 0xFFFFFFFF
    for byte in data:
        byte = int(f"{byte:08b}"[::-1], 2)
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    c = crc ^ 0xFFFFFFFF
    return int(f"{c:032b}"[::-1], 2)

# ---- simple string-ish hashes ----
def fnv1(data, offset):
    h = offset
    for b in data:
        h ^= b
        h = (h * 0x01000193) & 0xFFFFFFFF
    return h

def fnv1a(data, offset):
    h = offset
    for b in data:
        h = (h * 0x01000193) & 0xFFFFFFFF
        h ^= b
    return h

def djb2(data, init=5381):
    h = init
    for b in data:
        h = (h * 33 + b) & 0xFFFFFFFF
    return h

def djb2x(data, init=5381):
    h = init
    for b in data:
        h = ((h * 33) ^ b) & 0xFFFFFFFF
    return h

def sdbm(data, _init=0):
    h = 0
    for b in data:
        h = (b + (h << 6) + (h << 16) - h) & 0xFFFFFFFF
    return h

def fletcher16(data):
    c1 = c2 = 0
    for b in data:
        c1 = (c1 + b) % 255
        c2 = (c2 + c1) % 255
    return (c2 << 8) | c1

def adler16(data):
    s1 = s2 = 1
    for b in data:
        s1 = (s1 + b) % 65521
        s2 = (s2 + s1) % 65521
    return (s2 << 16) | s1

def mult_acc(data, p, init, add=0):
    h = init
    for b in data:
        h = (h * p + b + add) & 0xFFFFFFFF
    return h

def main():
    cache = {}
    for r, hi, lo in S:
        for lname in LAYOUT_NAMES:
            msg = dict(layouts(r))[lname]
            cache[(id(r), lname)] = msg
    # rebuild per-sample message lists per layout
    msgs = {lname: [] for lname in LAYOUT_NAMES}
    for r, hi, lo in S:
        d = dict(layouts(r))
        for lname in LAYOUT_NAMES:
            msgs[lname].append((d[lname], hi, lo))

    hits = []
    for lname in LAYOUT_NAMES:
        sample_msgs = msgs[lname]
        def ok(fn):
            for msg, hi, lo in sample_msgs:
                v = fn(msg)
                if not (v == (hi << 8 | lo) or v == (lo << 8 | hi)):
                    return False
            return True
        # CRC-16 space
        for poly, init, refin, refout, xorout in itertools.product(
                POLYS, INITS, (False, True), (False, True), (0x0000, 0xFFFF)):
            if ok(lambda m, p=poly, i=init, ri=refin, ro=refout, xo=xorout:
                  crc16(m, p, i, ri, ro, xo)):
                hits.append(f"CRC16 poly=0x{poly:04x} init=0x{init:04x} "
                            f"refin={refin} refout={refout} xorout=0x{xorout:04x} [{lname}]")
        # CRC-32 truncated
        for name, fn in [
            ("crc32 lo16", lambda m: crc32(m) & M16),
            ("crc32 hi16", lambda m: crc32(m) >> 16),
            ("crc32^ff lo16", lambda m: (crc32(m) ^ 0xFFFF) & M16),
            ("crc32 ri lo16", lambda m: crc32_refin(m) & M16),
        ]:
            if ok(fn):
                hits.append(f"{name} [{lname}]")
        # simple hashes with a few truncations
        for name, base in [
            ("fnv1", fnv1), ("fnv1a", fnv1a), ("djb2", djb2),
            ("djb2x", djb2x), ("sdbm", sdbm),
        ]:
            for off in (0x0000, 0xFFFF, 0x811C9DC5, 5381):
                if name.startswith("fnv"):
                    if ok(lambda m, o=off, f=base: f(m, o) & M16):
                        hits.append(f"{name}(off=0x{o:x})&lo16 [{lname}]")
                    if ok(lambda m, o=off, f=base: f(m, o) >> 16):
                        hits.append(f"{name}(off=0x{o:x})>>16 [{lname}]")
                else:
                    if ok(lambda m, o=off, f=base: f(m, o) & M16):
                        hits.append(f"{name}&lo16 [{lname}]")
                    if ok(lambda m, o=off, f=base: f(m, o) >> 16):
                        hits.append(f"{name}>>16 [{lname}]")
        # fletcher / adler
        if ok(fletcher16):
            hits.append(f"fletcher16 [{lname}]")
        if ok(adler16):
            hits.append(f"adler16 [{lname}]")
        # multiplicative accumulator: try primes with low/high 16
        for p in (0x01000193, 16777619, 31, 33, 131, 0x8005):
            for init in (0, 0xFFFF, 0x1D0F, 5381):
                for trunc in ("lo", "hi", "lo^ff"):
                    def mk(p=p, init=init, trunc=trunc):
                        def f(m):
                            h = init
                            for b in m:
                                h = (h * p + b) & 0xFFFFFFFF
                            if trunc == "hi":
                                return h >> 16
                            v = h & M16
                            return v ^ 0xFFFF if trunc == "lo^ff" else v
                        return f
                    if ok(mk()):
                        hits.append(f"mult p=0x{p:x} init=0x{init:x} {trunc} [{lname}]")
        # sum-based
        if ok(lambda m: sum(m) & M16):
            hits.append(f"sum&lo16 [{lname}]")
        if ok(lambda m: sum(m) >> 8):
            hits.append(f"sum>>8 [{lname}]")

    if hits:
        for h in hits:
            print("MATCH:", h)
    else:
        print("no match in", len(LAYOUT_NAMES), "layouts x wide hash space")

if __name__ == "__main__":
    main()
