#!/bin/sh
# Called by tuned with "start" when Performance begins and with "stop" when it ends.
#
# Never slower than this, so there is less to speed up first. The numbers of the processor are our own choice:
# steps that need less than a fifth of the power of the highest one. 419 MHz is what Android asks of the
# graphics for heavy pictures (EXPENSIVE_RENDERING in powerhint-shiba.json).
# A heat limit below these numbers wins.
#
# Speed limits (scaling_max_freq, max_freq) belong to /usr/libexec/pixel8-thermal, never set them here.
SMALL=1197000
MIDDLE=1221000
BIG=1164000
GRAPHICS=419000000
CPU=/sys/devices/system/cpu/cpufreq
GPU=/sys/class/devfreq

err=0
put() {
	[ ! -e "$2" ] || echo "$1" > "$2" || err=1
}

check() {
	[ ! -e "$2" ] || [ "$(cat "$2")" -ge "$1" ] || [ "$(cat "$2")" = "$(cat "${2%min_freq}max_freq")" ] || err=1
}

each() {
	$1 "$2" $CPU/policy0/scaling_min_freq
	$1 "$3" $CPU/policy4/scaling_min_freq
	$1 "$4" $CPU/policy8/scaling_min_freq
	for f in $GPU/*.gpu/min_freq; do
		$1 "$5" "$f"
	done
}

case "$1" in
start)	each put $SMALL $MIDDLE $BIG $GRAPHICS;;
stop)	each put 0 0 0 0;;		# no wish, as after the start of the phone: the lowest speed there is
verify)	each check $SMALL $MIDDLE $BIG $GRAPHICS;;
esac
exit $err
