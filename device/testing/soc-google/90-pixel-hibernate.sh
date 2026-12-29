#!/bin/busybox ash
# Load a hibernation image before a filesystem is mounted read-write. See
# pixel-hibernate, which writes the map.

log() {
	echo "hibernate: $*" > /dev/kmsg
}

resume() {
	uuid=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^pmos_boot_uuid=//p' | tail -n 1)
	[ -n "$uuid" ] || return
	boot=$(blkid | grep "$uuid" | head -n 1 | cut -d: -f1)
	[ -b "$boot" ] || return

	mkdir -p /tmp/hibernate
	mount -o ro "$boot" /tmp/hibernate || return
	table=$(cat /tmp/hibernate/hibernate.map 2>/dev/null)
	umount /tmp/hibernate
	[ -n "$table" ] || return

	loop=$(basename "$(readlink -f "$boot")")
	dev=$(cat "/sys/block/${loop%p*}/loop/backing_file")
	[ -b "$dev" ] || return
	echo "$table" | sed "s|@DEV@|$dev|" | dmsetup create hibernate || return

	log "looking for an image"
	echo 0 > /sys/power/resume_offset
	dmsetup info -c --noheadings --separator : -o major,minor hibernate > /sys/power/resume
	log "no image, normal boot"
	dmsetup remove hibernate
}

resume
