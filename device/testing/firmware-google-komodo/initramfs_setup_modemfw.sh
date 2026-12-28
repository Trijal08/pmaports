#!/bin/sh
# Universal single-stage initramfs hook for Google Caimito Modem Firmware
#
# Stages the files the s5xxx_modem driver expects under fixed names.  The
# driver deliberately parses nothing itself -- no CDT parse, no JSON, no gunzip,
# no tar builder -- so the resolution, decompression and packing all happen here:
#
#   samsung/s5400/handover.bin       board identifiers, IMEIs and their signature
#   samsung/s5400/rf_cfg.bin         this unit's RF_CFG image, decompressed
#   samsung/s5400/replay_region.bin  replay archive packed from the live dds.bin
#   samsung/s5400/kepler_config.bin  configuration of the GNSS receiver
#
# The replay archive carries an mtime and MAIN REJECTS A STALE ONE (it reaches
# ONLINE and then self-disables a few seconds later without ever servicing the
# IPC rings), which is why it is repacked here on every boot rather than shipped
# in the package.
#
# The `modem` partition is NOT mounted.  Its contents are build artifacts --
# modem.bin, hardware_config.json and the RF_CFG_* set, all under
# images/<baseband-tag>/ -- and the package provides them at the same path the
# mount used to supply, $FW/modem/images/, so the firmware and the carrier
# database in carrierconfig/ can be versioned together.  cfg.db is paired to the
# baseband by a shared <date>-B-<number> tag and a mismatch misbehaves, so they
# must move as one.
#
# `default` is a symlink inside the vendor image, so it survives extraction and
# does not have to be created by hand.
#
# The other three partitions stay mounted because what they carry is per-unit
# and cannot be shipped: modem_userdata holds this unit's replay/dds.bin, and
# efs and persist hold its calibration (modem/cpsha on persist signs
# the IMEIs).
set -e

FW=/sysroot/lib/firmware/samsung/s5400

echo "Initializing early-boot modem storage mounts..."

# 1. Create target directories directly on the persistent storage rootfs
mkdir -p "$FW/modem_userdata" "$FW/efs" "$FW/persist"

# 2. Mount each hardware partition directly into the /sysroot path
# These will stay cleanly mounted and transfer straight over to the running OS
# (the `modem` partition is deliberately absent -- see the comment above)
mount -t f2fs /dev/disk/by-partlabel/modem_userdata "$FW/modem_userdata" -o ro,nodev,nosuid
mount -t f2fs /dev/disk/by-partlabel/efs "$FW/efs" -o ro,nodev,nosuid
mount -t f2fs /dev/disk/by-partlabel/persist "$FW/persist" -o ro,nodev,nosuid

IMAGES="$FW/modem/images/default"
JSON="$IMAGES/hardware_config.json"
DDS="$FW/modem_userdata/replay/dds.bin"

# The modem saves its settings at run time and expects them at the next boot.
# Android saves them on these partitions, but exynos-modem does not write there,
# it has its own copies.  The modem gets what was saved last.
SAVED=/sysroot/var/lib/exynos-modem

# saved_newer <copy> <original>: true if the copy is complete and the newest
saved_newer() {
	[ -f "$1" ] && [ -f "$2" ] && [ "$1" -nt "$2" ] &&
		[ "$(wc -c < "$1")" -eq "$(wc -c < "$2")" ]
}

for nv in nv_normal.bin nv_protected.bin; do
	if saved_newer "$SAVED/efs/$nv" "$FW/efs/$nv"; then
		mount -o bind "$SAVED/efs/$nv" "$FW/efs/$nv" &&
			echo "Modem: $nv as saved by exynos-modem"
	fi
done

if [ -s "$SAVED/replay/dds.bin" ] && [ "$SAVED/replay/dds.bin" -nt "$DDS" ]; then
	DDS="$SAVED/replay/dds.bin"
fi

# Emit a little-endian u32.  Build the escape string first, then print it --
# command substitution would strip literal NUL bytes.
put_le32() {
	printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
		$(( $1        & 255)) \
		$(( ($1 >>  8) & 255)) \
		$(( ($1 >> 16) & 255)) \
		$(( ($1 >> 24) & 255)))"
}

# ---------------------------------------------------------------------------
# IMEIs -- from the devinfo partition, which is where Google's bootloader takes
# the ones in /chosen/config from.  So this works with any bootloader.
# ---------------------------------------------------------------------------
# devinfo_get <name>: print a string of the devinfo partition.
#
# It has records of a magic ("DIUS" if in use, "DIFR" if free), the length of
# what follows the header, the length of the name, the name and the value.  Both
# lengths are little endian and count the NUL that ends each string.
devinfo_get() {
	od -An -v -tu1 /dev/disk/by-partlabel/devinfo 2>/dev/null |
	awk -v name="$1" '
		{ for (i = 1; i <= NF; i++) b[n++] = $i }
		function le32(o) {
			return b[o] + 256 * (b[o + 1] + 256 * (b[o + 2] + 256 * b[o + 3]))
		}
		function str(o, len,	s) {
			for (; len > 0 && b[o]; len--)
				s = s sprintf("%c", b[o++])
			return s
		}
		END {
			for (o = 0; o + 12 < n; o++) {
				# "DIUS"
				if (b[o] != 68 || b[o + 1] != 73 ||
				    b[o + 2] != 85 || b[o + 3] != 83)
					continue
				len = le32(o + 4)
				klen = le32(o + 8)
				if (klen > len || o + 12 + len > n)
					continue
				if (str(o + 12, klen) == name) {
					print str(o + 12 + klen, len - klen)
					exit
				}
				o += 11 + len
			}
		}'
}

# get_imei <1|2>
get_imei() {
	imei=$(devinfo_get "imei$1")
	if [ -z "$imei" ] && [ -r "/proc/device-tree/chosen/config/imei$1" ]; then
		imei=$(tr -d '\0' < "/proc/device-tree/chosen/config/imei$1")
	fi
	echo "$imei"
}

# put_str <size> <string>: emit a string, padded with NULs
put_str() {
	{ printf '%s' "$2"; cat /dev/zero; } | head -c "$1"
}

IMEI1=$(get_imei 1)
IMEI2=$(get_imei 2)
CPSHA=$(head -c 64 "$FW/persist/modem/cpsha" 2>/dev/null || true)

# ---------------------------------------------------------------------------
# handover.bin + rf_cfg.bin -- resolve this unit against the vendor config table
# ---------------------------------------------------------------------------
# Three sources for the same identifiers, in preference order:
#
#   /proc/device-tree/chosen/plat -- the decoded CDT exactly as the bootloader
#   publishes it, one big-endian cell per identifier.  Preferred: it does not
#   depend on the boot image, nor on the kernel having accepted a bootconfig.
#
#   androidboot.cdt_hwid in /proc/bootconfig -- what the vendor stack reads,
#   kept only as a last resort.  The bootloader hands the kernel a bootconfig
#   whose size field spans its own 20-byte trailer, and since "bootconfig:
#   Reject unexpected data after null character" the kernel discards the whole
#   blob instead of parsing what precedes the padding, so /proc/bootconfig
#   comes up empty.  It is likewise empty when the running boot image carries
#   no bootconfig section at all.
#
#   board_ids -- what one of the above gave on an earlier boot.  Both come from
#   Google's bootloader, and one that is loaded after it (U-Boot, uniLoader)
#   does not have to pass them on.  The identifiers never change.
#
# The first two name three fields differently; the driver's struct comments give the
# mapping (rf_sku is the CDT's modem_sku, board is its stage).
PLAT=/proc/device-tree/chosen/plat

# A DT cell is big-endian, so read it as one hex run rather than per byte.
be32() { printf '%d' "0x$(od -An -tx1 -N4 "$1" | tr -d ' \n')"; }

IDS=
if [ -r "$PLAT/platform" ]; then
	PLATFORM=$(be32 "$PLAT/platform"); PRODUCT=$(be32 "$PLAT/product")
	BOARD=$(be32 "$PLAT/stage");       VARIANT=$(be32 "$PLAT/variant")
	MAJOR=$(be32 "$PLAT/major");       MINOR=$(be32 "$PLAT/minor")
	RF_SKU=$(be32 "$PLAT/modem_sku");  MODEM_HW=$(be32 "$PLAT/modem_hw")
	RF_SUB=$(be32 "$PLAT/rf_sub")
	IDS=chosen/plat
else
	CDT=$(sed -n 's/.*androidboot\.cdt_hwid = "0x\([0-9a-fA-F]*\)".*/\1/p' \
		/proc/bootconfig 2>/dev/null || true)
	if [ -n "$CDT" ]; then
		# androidboot.cdt_hwid packs fixed-width hex nibbles (vendor
		# cbd scan_cdt_property_data); the trailing 8 are vestigial.
		h() { printf '%d' "0x$(echo "$CDT" | cut -c"$1"-"$2")"; }
		PLATFORM=$(h 1 4);   PRODUCT=$(h 5 6);    BOARD=$(h 7 8)
		MAJOR=$(h 9 12);     MINOR=$(h 13 14);    VARIANT=$(h 15 16)
		RF_SKU=$(h 17 18);   MODEM_HW=$(h 19 20); RF_SUB=$(h 21 24)
		IDS=cdt_hwid
	fi
fi

BOARD_IDS="$FW/board_ids"
if [ -n "$IDS" ]; then
	for v in PLATFORM PRODUCT BOARD VARIANT MAJOR MINOR RF_SKU MODEM_HW RF_SUB; do
		eval "echo $v=\$$v"
	done > "$BOARD_IDS.new"
	mv "$BOARD_IDS.new" "$BOARD_IDS"
elif [ -s "$BOARD_IDS" ]; then
	. "$BOARD_IDS"
	IDS=board_ids
fi

if [ -n "$IDS" ] && [ -r "$JSON" ]; then

	# Pick the configurations[] entry by (platform, product), then the
	# config_table row by the remaining identifiers -- same as vendor cbd.
	# Target vars are w-prefixed: an awk builtin (e.g. RS = record separator)
	# would otherwise wreck the parse.  Compare with +0 to force numeric.
	ROW=$(awk -v wplat="$PLATFORM" -v wprod="$PRODUCT" -v wstage="$BOARD" \
		  -v wmajor="$MAJOR" -v wminor="$MINOR" -v wsku="$RF_SKU" \
		  -v wmhw="$MODEM_HW" -v wsub="$RF_SUB" '
		function num(s) { gsub(/[^0-9]/, "", s); return s + 0 }
		/"platform"/    { p = num($0) }
		/"product"/     { pr = num($0) }
		/"config_file"/ { cf = $0
				  sub(/.*"config_file"[^"]*"/, "", cf)
				  sub(/".*/, "", cf) }
		/"stage"/       { st = num($0) }
		/"major"/       { mj = num($0) }
		/"minor"/       { mn = num($0) }
		/"rf_sub"/      { rs = num($0) }
		/"rf_sku"/      { rk = num($0) }
		/"rfid"/        { rid = num($0) }
		/"hwinfo"/      { hw = num($0) }
		/"modem_hw"/    { mh = num($0)
				  if (p == wplat+0 && pr == wprod+0 && st == wstage+0 &&
				      mj == wmajor+0 && mn == wminor+0 && rs == wsub+0 &&
				      rk == wsku+0 && mh == wmhw+0) {
					  print cf, rid, hw
					  exit
				  } }
	' "$JSON")

	if [ -n "$ROW" ]; then
		RF_FILE=${ROW%% *}; REST=${ROW#* }
		RFID=${REST%% *};   HWINFO=${REST#* }
		RF_FILE=${RF_FILE##*/}	# config_file is an absolute vendor path
		echo "Modem: $IDS -> rfid=$RFID hwinfo=$HWINFO $RF_FILE"

		# What the firmware wants to know about the board: version, project,
		# revision, major, minor, modem SKU, modem hardware, 3 words for
		# flags, RF sub-ID, RF configuration and 4 reserved words, of which
		# the vendor's daemon uses three.  Then both IMEIs, and their
		# signature.
		{
			put_le32 1
			put_le32 "$PLATFORM"
			put_le32 "$HWINFO"
			put_le32 "$MAJOR"
			put_le32 "$MINOR"
			put_le32 "$RF_SKU"
			put_le32 "$MODEM_HW"
			put_le32 0
			put_le32 0
			put_le32 0
			put_le32 "$RF_SUB"
			put_le32 "$RFID"
			put_le32 "$PRODUCT"
			put_le32 "$BOARD"
			put_le32 "$VARIANT"
			put_le32 0
			put_str 16 "$IMEI1"
			put_str 16 "$IMEI2"
			put_str 65 "$CPSHA"
		} > "$FW/handover.bin.new"

		# Without all of it the modem does not work, so then rather keep
		# what an earlier boot has made.
		if [ "${#IMEI1}" -eq 15 ] && [ "${#CPSHA}" -eq 64 ] &&
		   [ "$(wc -c < "$FW/handover.bin.new")" -eq 161 ]; then
			mv "$FW/handover.bin.new" "$FW/handover.bin"
		else
			rm -f "$FW/handover.bin.new"
			echo "Modem: WARNING no IMEI or cpsha; handover.bin not staged"
		fi

		# config_file has no suffix but the partition ships RF_CFG_*.gz;
		# the firmware loader only auto-decompresses xz/zstd, so normalise
		# to raw here.  Accept either the .gz or a raw drop-in.
		if [ -r "$IMAGES/$RF_FILE.gz" ]; then
			gunzip -c "$IMAGES/$RF_FILE.gz" > "$FW/rf_cfg.bin"
		elif [ -r "$IMAGES/$RF_FILE" ]; then
			if [ "$(od -An -tx1 -N2 "$IMAGES/$RF_FILE" | tr -d ' ')" = "1f8b" ]; then
				gunzip -c "$IMAGES/$RF_FILE" > "$FW/rf_cfg.bin"
			else
				cp "$IMAGES/$RF_FILE" "$FW/rf_cfg.bin"
			fi
		else
			echo "Modem: WARNING $RF_FILE(.gz) missing; rf_cfg.bin not staged"
		fi
	else
		echo "Modem: WARNING no config_table row matches this unit ($IDS)"
	fi
else
	echo "Modem: WARNING no HW ids (chosen/plat, bootconfig, board_ids) or hardware_config.json"
fi

# ---------------------------------------------------------------------------
# replay_region.bin -- repack the LIVE dds.bin on every boot.  One GNU-tar
# member, byte-for-byte as the vendor cbd builds it.  busybox tar cannot set
# owner/mode/mtime (and --format=ustar would emit the wrong "ustar\0" magic --
# MAIN wants GNU's "ustar  \0"), so write the 512-byte header by hand.
# ---------------------------------------------------------------------------
REPLAY_SIZE=524288

if [ -r "$DDS" ]; then
	SZ=$(wc -c < "$DDS")
	if [ "$SZ" -le $((REPLAY_SIZE - 1536)) ]; then
		HDR=$(mktemp)
		dd if=/dev/zero of="$HDR" bs=512 count=1 2>/dev/null

		# Header is pre-zeroed, so each field's trailing NUL comes for free.
		w() { printf '%s' "$2" | dd of="$HDR" bs=1 seek="$1" conv=notrunc 2>/dev/null; }
		w 0   'replay/dds.bin'				# name[100]
		w 100 '0000666'					# mode
		w 108 '0001751'					# uid 1001 (radio)
		w 116 '0001750'					# gid 1000 (system)
		w 124 "$(printf '%011o' "$SZ")"			# size
		w 136 "$(printf '%011o' "$(date +%s)")"		# mtime -- must be fresh
		w 148 '        '				# chksum: spaces while summing
		w 156 '0'					# typeflag: regular file
		w 257 'ustar  '					# magic+version "ustar  \0"
		w 265 'radio'					# uname
		w 297 'system'					# gname

		SUM=$(od -An -tu1 -v "$HDR" |
		      awk '{ for (i = 1; i <= NF; i++) s += $i } END { print s }')
		w 148 "$(printf '%06o' "$SUM")"			# 6 octal digits ...
		dd if=/dev/zero of="$HDR" bs=1 seek=154 count=1 conv=notrunc 2>/dev/null
		w 155 ' '					# ... NUL at [154], space at [155]

		cat "$HDR" "$DDS" > "$FW/replay_region.bin"
		rm -f "$HDR"

		# zero-pad to the TOC section size
		CUR=$(wc -c < "$FW/replay_region.bin")
		dd if=/dev/zero bs=1 count=$((REPLAY_SIZE - CUR)) \
			>> "$FW/replay_region.bin" 2>/dev/null
		echo "Modem: replay_region.bin repacked (dds.bin $SZ bytes)"
	else
		echo "Modem: WARNING dds.bin too large ($SZ); replay not staged"
	fi
else
	echo "Modem: WARNING $DDS missing; replay_region.bin not staged"
fi

# ---------------------------------------------------------------------------
# kepler_config.bin -- configuration of the GNSS receiver.  kepler.bin has a
# default one, but the vendor's daemon loads its own with the settings of
# /vendor/etc/gnss/gps.cfg.  Without them the receiver stays silent.  The block
# starts at offset 4 of the image, and its first word is its size.
# ---------------------------------------------------------------------------
KEPLER="$FW/kepler.bin"
KCFG="$FW/kepler_config.bin"

le32() { printf '%d' "0x$(od -An -tx1 -j"$2" -N4 "$1" | awk '{ print $4 $3 $2 $1 }')"; }

# set_cfg <offset> <bytes> <value>
set_cfg() {
	[ $(($1 + $2)) -le "$KSIZE" ] || return 0
	put_le32 "$3" | dd of="$KCFG" bs=1 seek=$(($1)) count="$2" conv=notrunc 2>/dev/null
}

if [ -r "$KEPLER" ]; then
	KSIZE=$(le32 "$KEPLER" 4)
	dd if="$KEPLER" bs=1 skip=4 count="$KSIZE" of="$KCFG" 2>/dev/null

	# Settings that differ between the daemon's defaults and the image
	set_cfg 0x004 4 2500		# RefClkUncertainty
	set_cfg 0x010 4 460800		# UartBaudRate
	set_cfg 0x020 4 0x28242c22	# IspTestConfig
	set_cfg 0x32c 2 100		# Codephase_bias_prenav
	set_cfg 0x334 4 0		# RficResetGpio
	set_cfg 0x33a 2 0		# dvfs_static_config
	set_cfg 0x37c 1 0		# mems_accel_gyro_type

	# Settings in gps.cfg
	set_cfg 0x00c 4 0x80008001	# RF misc control
	set_cfg 0x018 4 0x00020046	# aiding sources
	case "$FW" in
	*s5300)
		set_cfg 0x01c 4 0x5	# MEMS data
		set_cfg 0x20e 2 0x602f	# constellations
		;;
	*)
		set_cfg 0x01c 4 0x25
		set_cfg 0x20e 2 0x60ff
		;;
	esac
	set_cfg 0x233 1 0x24		# reference clock control
	set_cfg 0x23c 4 1		# scheduling
	set_cfg 0x257 1 1		# DCXO crystal type
	set_cfg 0x325 1 0		# mailbox disabled
	set_cfg 0x340 4 200		# VDR high end distance
	set_cfg 0x344 4 200		# VDR low end distance
	set_cfg 0x348 4 20		# VDR high end time
	set_cfg 0x34c 4 20		# VDR low end time
	set_cfg 0x37d 1 2		# UBSAN
	set_cfg 0x380 4 2		# NTN
	set_cfg 0x384 4 0		# SPI option
	set_cfg 0x38c 1 1		# timemark
	set_cfg 0x3ba 1 1		# hibernate monitor
	set_cfg 0x3bb 1 1		# custom navigation options
	set_cfg 0x3bc 1 1		# CN0 filter mode

	# SDL bypass and measurement corrections on, MTPL off
	set_cfg 0x02c 4 $((($(le32 "$KCFG" 44) & ~0x2) | 0x401))

	# Delays of the antenna paths, which are a calibration of the board
	case "$(tr '\0' ' ' < /proc/device-tree/compatible)" in
	*google,tokay*)  GPS=12368 BDS=164 L5=105888 ;;
	*google,caiman*) GPS=12371 BDS=123 L5=105888 ;;
	*)               GPS=12378 BDS=168 L5=105902 ;;
	esac
	set_cfg 0x29a 2 "$GPS"
	set_cfg 0x30e 2 "$BDS"
	set_cfg 0x31c 4 "$L5"
fi

echo "Modem setup complete. Proceeding to switch_root."
