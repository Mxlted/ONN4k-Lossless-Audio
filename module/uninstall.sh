#!/system/bin/sh
MODDIR=$(cd "$(dirname "$0")" && pwd) || exit 1
. "$MODDIR/common/compat.sh"
. "$MODDIR/common/mode.sh"

# Magisk can remove the module before Android has started. Capture everything
# the worker needs in memory, including functions, before the files disappear.
original=$(cat "$ORIGINAL_MODE" 2>/dev/null) || original=
pending=$(refresh_state) || pending=
[ "$STATE" = /data/adb/onn_lossless ] || exit 1
rm -rf "$STATE" || exit 1

restore_after_boot() {
	local i=0
	while [ "$(getprop sys.boot_completed)" != 1 ] && [ "$i" -lt 150 ]; do
		sleep 2
		i=$((i+1))
	done
	[ ! -e "$STATE" ] || return 0
	overlay_set disable || :
	i=0
	while [ "$i" -lt 30 ]; do
		# A fresh installation owns any new state. Never delete or change it.
		[ ! -e "$STATE" ] || return 0
		restore_mode "$original" "$pending" && return 0
		sleep 2
		i=$((i+1))
	done
	return 1
}

if [ "$(getprop sys.boot_completed)" = 1 ]; then
	restore_after_boot
else
	(
		cd / || exit 1
		trap '' HUP
		restore_after_boot
	) </dev/null >/dev/null 2>&1 &
fi
