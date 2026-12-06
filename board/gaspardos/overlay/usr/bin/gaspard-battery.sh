#!/bin/sh

found=no
for supply in /sys/class/power_supply/*; do
	[ -r "$supply/type" ] || continue
	IFS= read -r type < "$supply/type" || continue
	[ "$type" = Battery ] || continue
	present=1
	if [ -r "$supply/present" ]; then
		IFS= read -r present < "$supply/present" || continue
	fi
	[ "$present" != 0 ] || continue
	found=yes
	level='level unavailable'
	status='status unavailable'
	if [ -r "$supply/capacity" ] && IFS= read -r capacity < "$supply/capacity"; then
		case "$capacity" in ''|*[!0-9]*) ;; *) level="$capacity %" ;; esac
	fi
	if [ -r "$supply/status" ]; then
		IFS= read -r status < "$supply/status" || status='status unavailable'
	fi
	printf '%s : %s (%s)\n' "${supply##*/}" "$level" "$status"
done

[ "$found" = yes ] || printf 'No battery detected.\n'
