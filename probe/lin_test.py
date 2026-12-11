#!/usr/bin/env python3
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
BASE_TAIL = S[0][1] << 8 | S[0][2]

def delta(**kw):
    r = rec(**kw)
    for rr, hi, lo in S[1:]:
        if rr == r:
            return (hi << 8 | lo) ^ BASE_TAIL
    raise KeyError(kw)

def check(ds, label):
    for k in range(1, len(ds) + 1):
        for combo in itertools.combinations(range(len(ds)), k):
            x = 0
            for c in combo:
                x ^= ds[c]
            if x == 0:
                return f"{label}: consistent (subset {combo})"
    return f"{label}: no zero-subset (inconclusive)"

mm_d = [delta(mm=v) for v in (1, 0x0F, 0x1F, 0x3B)]
hh_d = [delta(hh=v) for v in (0x01, 0x0C, 0x17)]
ss_d = [delta(ss=v) for v in (1, 0x1E, 0x3B)]
wd_d = [delta(wd=v) for v in (0x01, 0x02, 0x7E)]
print("mm:", [hex(x) for x in mm_d], check(mm_d, "mm"))
print("hh:", [hex(x) for x in hh_d], check(hh_d, "hh"))
print("ss:", [hex(x) for x in ss_d], check(ss_d, "ss"))
print("wd:", [hex(x) for x in wd_d], check(wd_d, "wd"))
print("hh0 ^ hh1:", hex(delta(hh=0) ^ delta(hh=1)))
print("id1:", hex(delta(id=1)), "id2:", hex(delta(id=2)))
print("wd7E:", hex(delta(wd=0x7E)), "wd01:", hex(delta(wd=1)))
