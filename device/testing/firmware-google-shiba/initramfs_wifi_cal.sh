#!/bin/sh
# The American Pixel 8 with mmWave (GKWS6) has other limits for a busy Wi-Fi
# channel. All other models have the same calibration file.
#
# brcmfmac looks for a file with the name of the board first. No package has
# that one, so this does not get in the way of an update.
FW=/sysroot/lib/firmware/brcm
BOARD="$FW/brcmfmac4398d0-pcie.google,shiba.txt"

if grep -qsw GKWS6 /proc/bootconfig && [ -s "$FW/bcmdhd.cal_MMW" ]; then
	ln -sf bcmdhd.cal_MMW "$BOARD"
elif [ -L "$BOARD" ]; then
	rm "$BOARD"
fi
