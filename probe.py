"""Read-only probe: dump the Spotlight's HID++ feature table, name, firmware, battery."""
import sys

from hidpp import FEATURE_NAMES, HidppError, Spotlight


def main():
    last = None
    for idx in (0xFF, 0x00, 0x01):
        try:
            s = Spotlight(idx)
        except OSError as e:
            sys.exit(f"open failed: {e}")
        try:
            print(f"device index {idx:#04x}: HID++ protocol {'.'.join(map(str, s.ping()))}")
            break
        except HidppError as e:
            last = e
            s.close()
    else:
        sys.exit(f"no HID++ reply on any device index: {last}")

    print("\nidx  id      type ver  name")
    for i, fid, ftype, ver in s.list_features():
        flags = "".join(c for bit, c in ((0x80, "O"), (0x40, "H"), (0x20, "E")) if ftype & bit)
        print(f"{i:>3}  {fid:#06x}  {flags:<4} v{ver}   {FEATURE_NAMES.get(fid, '?')}")

    try:
        n = s.feature(0x0005, 0)[0]
        name = b""
        while len(name) < n:
            name += bytes(s.feature(0x0005, 1, len(name)))
        print("\nname:", name[:n].decode(errors="replace"))
    except HidppError as e:
        print("name:", e)

    try:
        r = s.feature(0x1000, 0)
        print(f"battery: {r[0]}% (next level {r[1]}%), status code {r[2]}")
    except HidppError as e:
        print("battery:", e)

    try:
        ents = s.feature(0x0003, 0)[0]
        for e in range(ents):
            r = s.feature(0x0003, 1, e)
            kind = {0: "main", 1: "bootloader", 2: "hardware", 3: "touchpad", 4: "optical", 5: "softdevice"}.get(r[0] & 0x0F, r[0])
            print(f"fw[{e}] {kind}: {bytes(r[1:4]).decode(errors='replace')} {r[4]:02x}.{r[5]:02x} build {r[6]:02x}{r[7]:02x}")
    except HidppError as e:
        print("fw:", e)


main()
