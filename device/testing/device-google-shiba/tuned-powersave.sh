#!/bin/sh
# Called by tuned with "start" when Power Saver begins and with "stop" when it ends.
#
# Tells the scheduler that no program needs more than 440 of the 1024 the fastest core can do.
# That is 1572 MHz on the middle cores, the last speed that leaves the memory at its lowest clock,
# and 1298 MHz on the big one, which is just what the same number gives there. The small cores are
# below 440 and keep all speeds. From 955 MHz on they ask for a faster memory (676 MHz).
#
# 300 is what a real-time task gets at least, whatever its load. It is 1024 otherwise, which wakes
# the big core for every such task. It has to be more than a small core can do (264, or 182 with
# the capacities of Google): the kernel looks only at this number to choose the core of a real-time
# task, never at its load, and the program that draws the desktop is one. With less it can end up on a
# small core and stay there. 300 is 1065 MHz on a middle core, which speeds up if there is more to do.
#
# Speed limits (scaling_max_freq, max_freq) belong to /usr/libexec/pixel8-thermal, never set them here.
MOST=440
REALTIME=300
MIN=/proc/sys/kernel/sched_util_clamp_min
MAX=/proc/sys/kernel/sched_util_clamp_max
OLD=/run/pixel8-power-saver

[ -e $MAX ] || exit 0		# a kernel without CONFIG_UCLAMP_TASK
# "read" gets only the first digit of these files
min=$(cat $MIN)
max=$(cat $MAX)

# The kernel refuses a maximum below the minimum, so the order counts
case "$1" in
start)
	[ -s $OLD ] || echo "$min $max" > $OLD
	[ "$min" -le $REALTIME ] || echo $REALTIME > $MIN || exit 1
	[ "$max" -le $MOST ] || echo $MOST > $MAX
	;;
stop)
	if [ -s $OLD ]; then
		read -r min max < $OLD
	elif [ "$max" = $MOST ]; then	# the old values could not be saved
		min=1024 max=1024
	else
		exit 0
	fi
	echo "$max" > $MAX && echo "$min" > $MIN && rm -f $OLD
	;;
verify)
	[ "$min" -le $REALTIME ] && [ "$max" -le $MOST ]
	;;
esac
