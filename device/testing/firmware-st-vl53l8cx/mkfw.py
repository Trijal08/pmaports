#!/usr/bin/env python3
# Usage: mkfw.py vl53l8cx_buffers.h vl53l8cx.bin
# Writes the firmware file of the Linux driver: the firmware, the default
# configuration, the crosstalk data and the checksum of the firmware.
import re
import struct
import sys

CHECKSUM = 0x0c0b6c9e
SIZES = {
    "VL53L8CX_FIRMWARE": 0x15000,
    "VL53L8CX_DEFAULT_CONFIGURATION": 972,
    "VL53L8CX_DEFAULT_XTALK": 776,
}

with open(sys.argv[1], encoding="utf-8") as f:
    text = f.read()
# The value that ST uses for one target per zone
text = text.replace("VL53L8CX_FW_NBTAR_RANGING", "2")
text = re.sub(r"/\*.*?\*/|//[^\n]*", "", text, flags=re.S)

out = b""
for name, size in SIZES.items():
    body = re.search(name + r"\[\] = \{(.*?)\};", text, re.S)[1]
    data = bytes(int(x, 0) for x in re.split(r"[\s,]+", body) if x)
    if len(data) != size:
        sys.exit(f"{name}: {len(data)} bytes instead of {size}")
    out += data

with open(sys.argv[2], "wb") as f:
    f.write(out + struct.pack(">I", CHECKSUM))
