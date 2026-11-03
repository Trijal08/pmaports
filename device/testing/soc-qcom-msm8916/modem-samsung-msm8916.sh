#!/bin/sh

compatible=$(cat -v /proc/device-tree/compatible | cut -d^ -f1)

if
	[ $compatible = "samsung,a3u-eur" ]	|| \
	[ $compatible = "samsung,a5u-eur" ]	|| \
	[ $compatible = "samsung,grandmax" ]	|| \
	[ $compatible = "samsung,j5" ]		|| \
	[ $compatible = "samsung,rossa" ]	|| \
	[ $compatible = "samsung,serranove" ]
then
	echo "ID_MM_QMI_FACILITY_LOCK_QUERY_REDUCED=1"
fi
