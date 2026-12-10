"""Minimal HID++ 2.0 client for the Logitech Spotlight over Bluetooth LE (macOS, hidapi)."""
import ctypes
import time

import hid

VID, PID = 0x046D, 0xB503
LONG = 0x11          # HID++ long report id (20 bytes total)
SW_ID = 0x0D         # our software id, used to pick our replies out of the stream (Spot uses 0x0B and 0x0C)

FEATURE_NAMES = {
    0x0000: "Root",
    0x0001: "FeatureSet",
    0x0003: "DeviceFwVersion",
    0x0005: "DeviceName",
    0x0020: "ConfigChange",
    0x0021: "UniqueRandomId32",
    0x00C2: "DfuControlSigned",
    0x00D0: "Dfu",
    0x1000: "BatteryStatus",
    0x1004: "UnifiedBattery",
    0x1814: "ChangeHost",
    0x1815: "HostsInfo",
    0x1A00: "PresenterControl",
    0x1A01: "Sensor3D",
    0x1B04: "ReprogControlsV4",
    0x1C00: "PersistentRemappableAction",
    0x1D4B: "WirelessDeviceStatus",
    0x1DF3: "EquadDJDebugInfo",
    0x1E00: "EnableHiddenFeatures",
    0x1F1F: "FirmwareProperties",
    0x2201: "AdjustableDpi",
    0x2205: "PointerSpeed",
    0x2250: "AngleSnapping",
    0x8070: "ColorLedEffects",
    0x8123: "ForceFeedback/Haptic",
}


class HidppError(Exception):
    pass


class Spotlight:
    def __init__(self, dev_index=0xFF):
        self.dev = hid.device()
        path = None
        for d in hid.enumerate(VID, PID):
            if d["usage_page"] == 0xFF43:
                path = d["path"]
        if path is None:
            raise HidppError("Spotlight not found (is it awake and connected over Bluetooth?)")
        # hidapi seizes the device by default on macOS, which fails for a device that is
        # also a keyboard/mouse. Open shared instead. Must come after enumerate(), because
        # hid_init() resets the flag to exclusive.
        ctypes.CDLL(hid.__file__).hid_darwin_set_open_exclusive(0)
        self.dev.open_path(path)
        self.dev.set_nonblocking(True)
        self.idx = dev_index
        self._features = {}

    def close(self):
        self.dev.close()

    def read(self, timeout=1.0):
        """Next raw report (list of ints) or None."""
        end = time.time() + timeout
        while time.time() < end:
            r = self.dev.read(64)
            if r:
                return r
            time.sleep(0.002)
        return None

    def call(self, feat_index, func, *params, timeout=1.5):
        msg = [LONG, self.idx, feat_index, (func << 4) | SW_ID] + list(params)
        msg += [0] * (20 - len(msg))
        self.dev.write(bytes(msg))
        end = time.time() + timeout
        while time.time() < end:
            r = self.read(end - time.time())
            if not r or r[0] != LONG:
                continue
            if r[2] == 0xFF and r[3] == feat_index and r[4] == msg[3]:
                raise HidppError(f"HID++ error {r[5]:#04x} on feature index {feat_index} func {func}")
            if r[2] == feat_index and r[3] == msg[3]:
                return r[4:]
        raise HidppError(f"timeout on feature index {feat_index} func {func}")

    def feature_index(self, feat_id):
        if feat_id not in self._features:
            r = self.call(0x00, 0, feat_id >> 8, feat_id & 0xFF)
            if r[0] == 0:
                raise HidppError(f"feature {feat_id:#06x} not present")
            self._features[feat_id] = r[0]
        return self._features[feat_id]

    def feature(self, feat_id, func, *params, **kw):
        return self.call(self.feature_index(feat_id), func, *params, **kw)

    def ping(self):
        r = self.call(0x00, 1, 0, 0, 0x5A)
        return r[0], r[1]

    def list_features(self):
        fs = self.feature_index(0x0001)
        count = self.call(fs, 0)[0]
        out = []
        for i in range(count + 1):
            r = self.call(fs, 1, i)
            fid = (r[0] << 8) | r[1]
            self._features[fid] = i
            out.append((i, fid, r[2], r[3]))
        return out
