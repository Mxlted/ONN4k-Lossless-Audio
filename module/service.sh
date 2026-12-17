#!/system/bin/sh
MODDIR=$(cd "$(dirname "$0")" && pwd) || exit 1
. "$MODDIR/common/compat.sh"
umask 077
if [ "${1:-}" = --watch ]; then
	. "$MODDIR/common/dtshd.sh"
	. "$MODDIR/common/mode.sh"
	[ "$(cat "$PROC/sys/kernel/random/boot_id")" = "$2" ] &&
		[ -d "$STATE/lock-$2" ] && check_running || exit 1
	. "$MODDIR/common/home.sh"
	. "$MODDIR/common/watch.sh"
	watch_services "$2"
	exit 0
fi
. "$MODDIR/common/apply.sh"

until [ "$(getprop sys.boot_completed)" = 1 ]; do
	module_enabled || exit 0
	sleep 2
done
module_enabled || exit 0
# On jarvis2, BootCompleted can precede the end of audio initialization.
# Keep the original post-boot grace period as well as apply's readiness checks.
sleep 15
module_enabled || exit 0

mkdir -p "$STATE" && chmod 0700 "$STATE" || exit 1
boot=$(cat "$PROC/sys/kernel/random/boot_id") || exit 1
case "$boot" in ''|*[!0-9a-f-]*) exit 1 ;; esac

# Atomic same-boot exclusion. A stale lock from a power loss must not
# prevent the next boot from seeing the pending marker.
for dir in "$STATE"/lock-*; do
	[ "$dir" = "$STATE/lock-$boot" ] || rmdir "$dir" 2>/dev/null
done
mkdir "$STATE/lock-$boot" 2>/dev/null || exit 0
rmdir "$STATE/refresh.lock" 2>/dev/null || :
rm -f "$STATE/home.attempt" "$STATE/home.result" "$STATE/listener.pids" "$STATE/watcher.pid" "$STATE/home.pipe"
apply_main "$boot" || exit 1
if check_running; then
	(
		cd / || exit 1
		trap '' HUP
		exec "$BB" sh "$MODDIR/service.sh" --watch "$boot"
	) </dev/null >/dev/null 2>&1 &
fi
