#!/bin/sh
# Single-stage initramfs hook for the modem firmware of the Google Pixel 8
#
# Stages the files the s5xxx_modem driver expects under fixed names.  The
# driver deliberately parses nothing itself, so this happens here:
#
#   samsung/s5300/handover.bin       board identifiers, IMEIs and their signature
#   samsung/s5300/replay_region.bin  replay archive packed from the live dds.bin
#
# The replay archive carries an mtime and MAIN REJECTS A STALE ONE (it reaches
# ONLINE and then self-disables a few seconds later without ever servicing the
# IPC rings), which is why it is repacked here on every boot rather than shipped
# in the package.
#
# Unlike the S5400 of the other Pixel 9 phones, the S5300 has its RF settings in
# modem.bin.  So there is no RF_CFG image and no hardware_config.json here, and
# the RF configuration is the "rfid" that the bootloader gives, or 0 without it.
#
# The `modem` partition is NOT mounted: the package provides its contents at the
# same path, $FW/modem/images/, so that the firmware and the carrier database in
# carrierconfig/ always fit together.  The other three partitions carry what
# belongs to this unit, and cannot be shipped.
set -e

FW=/sysroot/lib/firmware/samsung/s5300

echo "Initializing early-boot modem storage mounts..."

# 1. Create target directories directly on the persistent storage rootfs
STATE=/sysroot/var/lib/pixel8
mkdir -p "$FW/modem_userdata" "$FW/efs" "$FW/persist" "$STATE"

# What is written from here on has the IMEIs and data of the SIM in it
umask 077

# 2. Mount each hardware partition directly into the /sysroot path
# These will stay cleanly mounted and transfer straight over to the running OS
#
# They belong to Android and must not change, so do not let the file system
# replay its log either.  A partition that does not mount is not a reason to
# leave out the others: the speakers and sensors have files in persist, too.
mount_ro() {
	mount -t f2fs "/dev/disk/by-partlabel/$1" "$FW/$1" -o ro,norecovery,nodev,nosuid 2>/dev/null ||
	mount -t ext4 "/dev/disk/by-partlabel/$1" "$FW/$1" -o ro,noload,nodev,nosuid 2>/dev/null ||
		echo "Modem: WARNING cannot mount $1"
}

for part in modem_userdata efs persist; do
	mount_ro "$part"
done

DDS="$FW/modem_userdata/replay/dds.bin"

# The modem saves its settings at run time and expects them at the next boot.
# Android saves them on these partitions, but exynos-modem does not write there,
# it has its own copies.  The modem gets what was saved last.
SAVED=/sysroot/var/lib/exynos-modem

# aside <file> <why>: exynos-modem serves what it has to the modem, so a file that
# must not be used has to go.  The first one stays, as it may show what went
# wrong, and those of later boots replace each other.
aside() {
	to="$SAVED/$1.$2"
	[ ! -e "$to" ] || to="$to-latest"
	mv -f "$SAVED/$1" "$to"
}

# Bad settings let the modem come online and stop some seconds later, and the
# driver would start it with the same ones for ever.  So each boot with saved
# settings is a trial, until pixel8-modem-check of device-google-shiba has seen
# the modem stay up.  After two trials without an end Android's settings are
# used.  Remove modem-android-settings to let the modem use its own again.
TRIAL="$STATE/modem-trial"
ANDROIDS="$STATE/modem-android-settings"
USED=

if [ -f "$TRIAL" ] && [ "$(wc -l < "$TRIAL")" -ge 2 ]; then
	: > "$ANDROIDS"
fi

if [ -e "$ANDROIDS" ]; then
	echo "Modem: using Android's settings, because of $ANDROIDS"
	for f in efs/nv_normal.bin efs/nv_protected.bin replay/dds.bin; do
		[ ! -e "$SAVED/$f" ] || aside "$f" not-used
	done
fi

# whole <copy> <original>: true if nothing is missing in the copy.  exynos-modem
# gets such a file in parts, and one that lacks some must never reach the modem.
# So both have the same size and start, and no block of 4096 bytes is empty that
# the original has filled.  The other way round is fine, the modem may fill one.
whole() {
	[ "$(wc -c < "$1")" -eq "$(wc -c < "$2")" ] || return 1
	{ od -An -v -tx1 "$1"; echo end; od -An -v -tx1 "$2"; } | awk '
		$1 == "end" { second = 1; n = 0; next }
		n == 0 { magic[second + 0] = $1 $2 $3 $4 }
		/[1-9a-f]/ { full[second + 0, int(n / 256)] = 1 }
		{ n++ }
		END {
			bad = magic[0] != magic[1]
			for (i = 0; i * 256 < n; i++)
				if (full[1, i] && !full[0, i])
					bad = 1
			exit bad
		}'
}

for nv in nv_normal.bin nv_protected.bin; do
	[ -f "$SAVED/efs/$nv" ] && [ -f "$FW/efs/$nv" ] &&
		[ "$SAVED/efs/$nv" -nt "$FW/efs/$nv" ] || continue
	if whole "$SAVED/efs/$nv" "$FW/efs/$nv"; then
		mount -o bind "$SAVED/efs/$nv" "$FW/efs/$nv" && USED=yes &&
			echo "Modem: $nv as saved by exynos-modem"
	else
		aside "efs/$nv" incomplete
		echo "Modem: WARNING $nv of exynos-modem is not complete, taking Android's"
	fi
done

if [ -s "$SAVED/replay/dds.bin" ] &&
   { [ ! -s "$DDS" ] || [ "$SAVED/replay/dds.bin" -nt "$DDS" ]; }; then
	DDS="$SAVED/replay/dds.bin"
	USED=yes
fi

# Only systemd starts pixel8-modem-check, so without it no trial would ever end
if [ -n "$USED" ] && [ -e /sysroot/usr/libexec/pixel8-modem-check ] &&
   [ -e /sysroot/usr/lib/systemd/systemd ]; then
	echo trial >> "$TRIAL"
	sync
else
	rm -f "$TRIAL"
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
# handover.bin -- what the firmware wants to know about this unit
# ---------------------------------------------------------------------------
# /proc/device-tree/chosen/plat has the identifiers of the board, one big-endian
# cell each.  They come from Google's bootloader, and one that is loaded after it
# (U-Boot, uniLoader) does not have to pass them on.  They never change, so keep
# them for that case.
PLAT=/proc/device-tree/chosen/plat
BOARD_IDS="$FW/board_ids"

# A DT cell is big-endian, so read it as one hex run rather than per byte.
be32() { printf '%d' "0x$(od -An -tx1 -N4 "$1" | tr -d ' \n')"; }

IDS=
if [ -r "$PLAT/platform" ]; then
	PLATFORM=$(be32 "$PLAT/platform"); PRODUCT=$(be32 "$PLAT/product")
	BOARD=$(be32 "$PLAT/stage");       VARIANT=$(be32 "$PLAT/variant")
	MAJOR=$(be32 "$PLAT/major");       MINOR=$(be32 "$PLAT/minor")
	RF_SKU=$(be32 "$PLAT/modem_sku");  MODEM_HW=$(be32 "$PLAT/modem_hw")
	RF_SUB=$(be32 "$PLAT/rf_sub");     RFID=0
	if [ -r "$PLAT/rfid" ]; then
		RFID=$(be32 "$PLAT/rfid")
	fi
	IDS=chosen/plat

	for v in PLATFORM PRODUCT BOARD VARIANT MAJOR MINOR RF_SKU MODEM_HW \
		 RF_SUB RFID; do
		eval "echo $v=\$$v"
	done > "$BOARD_IDS.new"
	mv "$BOARD_IDS.new" "$BOARD_IDS"
elif [ -s "$BOARD_IDS" ]; then
	. "$BOARD_IDS"
	IDS=board_ids
fi

if [ -n "$IDS" ]; then
	echo "Modem: $IDS -> rfid=$RFID"

	# Version, project, revision, major, minor, modem SKU, modem hardware, 3
	# words for flags, RF sub-ID, RF configuration and 4 reserved words, of
	# which the vendor's daemon uses three.  The revision is always 0 here.
	# Then both IMEIs, and their signature.
	{
		put_le32 1
		put_le32 "$PLATFORM"
		put_le32 0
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

	# Without all of it the modem does not work, so then rather keep what an
	# earlier boot has made.
	if [ "${#IMEI1}" -eq 15 ] && [ "${#CPSHA}" -eq 64 ] &&
	   [ "$(wc -c < "$FW/handover.bin.new")" -eq 161 ]; then
		mv "$FW/handover.bin.new" "$FW/handover.bin"
	else
		rm -f "$FW/handover.bin.new"
		echo "Modem: WARNING no IMEI or cpsha; handover.bin not staged"
	fi
else
	echo "Modem: WARNING no board identifiers (chosen/plat, board_ids)"
fi

# ---------------------------------------------------------------------------
# replay_region.bin -- repack the LIVE dds.bin on every boot.  One GNU-tar
# member, byte-for-byte as the vendor cbd builds it.  busybox tar cannot set
# owner/mode/mtime (and --format=ustar would emit the wrong "ustar\0" magic --
# MAIN wants GNU's "ustar  \0"), so write the 512-byte header by hand.
# ---------------------------------------------------------------------------
REPLAY_SIZE=524288

# The modem stops shortly after the start with one of an earlier boot
rm -f "$FW/replay_region.bin"

if [ -s "$DDS" ]; then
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

echo "Modem setup complete. Proceeding to switch_root."
