"""Log every report the Spotlight sends, with the buttons either diverted or native.

usage: rawlog.py divert|native|asis
"""
import sys
import time

from hidpp import HidppError, Spotlight

CIDS = {0x50: "pointer click", 0xD8: "pointer hold", 0xD9: "next click", 0xDA: "next hold",
        0xDB: "back click", 0xDC: "back hold", 0xDF: "pointer double"}
RAWXY = (0xD8, 0xDA, 0xDC)

mode = sys.argv[1]
s = Spotlight()
reprog = s.feature_index(0x1B04)
if mode != "asis":
    for cid in CIDS:
        if cid == 0x50:
            continue
        if mode == "divert" or (mode == "mixed" and cid not in (0xD9, 0xDB)):
            flags = 0x33 if cid in RAWXY else 0x03
        else:
            flags = 0x22 if cid in RAWXY else 0x02      # valid bits set, divert/rawXY cleared
        try:
            s.feature(0x1B04, 3, 0, cid, flags, 0, 0)
        except HidppError as e:
            print(f"set {cid:#04x}: {e}", flush=True)
for cid in CIDS:
    r = s.feature(0x1B04, 2, 0, cid)
    print(f"cid {cid:#04x} {CIDS[cid]:<15} flags {r[2]:08b}", flush=True)
print(f"--- logging ({mode}) ---", flush=True)

t0 = time.time()
motion = 0
while True:
    r = s.read(0.5)
    if not r:
        continue
    t = time.time() - t0
    hexs = " ".join(f"{x:02x}" for x in r[:12])
    note = ""
    if r[0] == 0x11 and r[2] == reprog and r[3] & 0x0F == 0:
        if r[3] >> 4 == 0:
            cids = [(r[i] << 8) | r[i + 1] for i in (4, 6, 8, 10)]
            note = " | ".join(CIDS.get(c, hex(c)) for c in cids if c) or "released"
        elif r[3] >> 4 == 1:
            motion += 1
            if motion % 10 != 1:
                continue
            dx = int.from_bytes(bytes(r[4:6]), "big", signed=True)
            dy = int.from_bytes(bytes(r[6:8]), "big", signed=True)
            note = f"rawXY dx {dx} dy {dy} (1 of 10 shown)"
    elif r[0] == 0x02:
        motion += 1
        if motion % 10 != 1 and r[1] == 0 and r[2] == 0:
            continue
        note = "mouse report"
    elif r[0] == 0x01:
        note = "keyboard report"
    elif r[0] == 0x03:
        note = "consumer report"
    print(f"{t:7.2f}  {hexs}  {note}", flush=True)
