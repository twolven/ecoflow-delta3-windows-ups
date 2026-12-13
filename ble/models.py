"""Supported EcoFlow models: serial prefix -> (eflib Device class, display name).

Kept separate from bridge.py so scan.py can use it without bridge's module-level serial loading.
Every class listed here derives from eflib's Delta3Base, which parses the same
pd335_sys_pb2.DisplayPropertyUpload telemetry (src 0x02 / cmd_set 0xFE / cmd_id 0x15) the bridge reads.
Only the DELTA 3 Plus (P351) has been tested on real hardware.
"""
import importlib
from pathlib import Path
import sys

_VENDOR = str(Path(__file__).resolve().parent / "vendor" / "ha-ef-ble" / "custom_components" / "ef_ble")
if _VENDOR not in sys.path:
    sys.path.append(_VENDOR)  # appended: ef_ble/select.py would otherwise shadow the stdlib select module

from eflib.devices._delta3_base import Delta3Base

# eflib module -> display name. Prefixes come from each module's Device.SN_PREFIX.
_MODULES = (
    ("delta3_classic", "DELTA 3 Classic"),
    ("delta3", "DELTA 3"),
    ("delta3_air", "DELTA 3 Air"),
    ("delta3_plus", "DELTA 3 Plus"),
    ("delta3_max", "DELTA 3 Max"),
    ("delta3_max_plus", "DELTA 3 Max Plus"),
    ("delta3_ultra", "DELTA 3 Ultra"),
    ("delta3_ultra_plus", "DELTA 3 Ultra Plus"),
)
TESTED_PREFIXES = ("P351",)


def _build():
    table = {}
    for module_name, display in _MODULES:
        device = importlib.import_module("eflib.devices." + module_name).Device
        if not issubclass(device, Delta3Base):
            raise ImportError(f"eflib {module_name}.Device is not a Delta3Base; refusing to use it")
        for prefix in device.SN_PREFIX:
            table[prefix.decode("ascii")] = (device, display)
    return table


MODELS = _build()


def resolve(serial):
    """(Device class, display name) for a serial number, or None when the prefix is not supported."""
    return MODELS.get(serial[:4])


def supported_names():
    """Display names of all supported models, in table order, without duplicates."""
    names = []
    for _, display in MODELS.values():
        if display not in names:
            names.append(display)
    return names
