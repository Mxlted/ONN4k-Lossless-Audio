#!/bin/sh
# Exercise the installed entry points, real processes, parent checks and FIFO.
# Redirect all Android paths in an isolated copy, never on a device.
set -eu
cd "$(dirname "$0")/.."
SIM=$(mktemp -d)
export SIM
trap 'rm -rf "$SIM"' EXIT
mod=$SIM/module
bin=$SIM/bin
state=$SIM/state
bb=$(busybox which busybox)
boot=$(cat /proc/sys/kernel/random/boot_id)
mkdir -p "$bin" "$state/lock-$boot"
cp -R module "$mod"
sed -i -e "s|/data/adb/onn_lossless|$state|g" -e "s|^SYS=.*|SYS=$bin|" \
	-e "s|^BB=.*|BB=$bb|" "$mod/common/compat.sh" "$mod/uninstall.sh"
cat >> "$mod/common/compat.sh" <<'EOF'
# Short test intervals. Don't access real mounts or Android services.
module_running() { module_enabled && [ -d "$STATE" ]; }
mounted() { return 1; }
unmounted() { return 0; }
compat_check() { return 0; }
if [ -f "$SIM/visible_hal" ]; then AUDIO_HAL=$SIM/visible_hal; fi
getprop() {
	case "$1" in
	sys.boot_completed) cat "$SIM/boot" ;;
	ro.build.fingerprint) echo test ;;
	init.svc.droidaudio) if [ ! -e "$SIM/hide_service" ]; then echo running; fi ;;
	init.svc_debug_pid.*) echo 42 ;;
	init.svc.*) echo running ;;
	esac
}
sleep() {
	if [ "$1" = 15 ] && [ -f "$SIM/disable_while_waiting" ]; then
		touch "$SIM/delayed" "$MODDIR/disable"
	fi
	"$BB" sleep 0.05
}
EOF
cat > "$bin/sim" <<'EOF'
#!/bin/sh
cd "$SIM"
case "${0##*/}" in
logcat)
	echo "$$" >> logcat.starts
	if [ ! -e failed_once ]; then touch failed_once; exit 1; fi
	printf '[0,other.app/.Video,resume]\n[0,tv.launcher/.Home,resume]\n'
	exec sleep 60 ;;
cmd)
	# cmd package rejects the Magisk listener's FIFO as Binder stdin.
	if [ "$1" = package ] && [ -p /dev/stdin ]; then exit 1; fi
	if [ "$1" = package ]; then echo tv.launcher/.Home; else echo "$*" >> overlay; fi ;;
dumpsys)
	if [ "$3" = activity ] && [ -p /dev/stdin ]; then exit 1; fi
	case "$3" in
	activity) echo 'topResumedActivity=ActivityRecord{ab12 u0 tv.launcher/.Home t5}' ;;
	media.audio_flinger) echo 'digital_audio_mode : BYPASS'; echo 'Output thread 0x1 (MIXER):' ;;
	esac ;;
service)
	if [ "$1" = check ]; then echo 'Service media.audio_flinger: found'; exit 0; fi
	if [ -e unavailable ]; then touch attempted; exit 1; fi
	if [ "$3" = 22 ]; then
		echo "Result: Parcel(00000000 0000000$(cat mode) )"
	else
		echo "$5" >> writes
		echo "$5" > mode
	fi ;;
*) exit 1 ;;
esac
EOF
chmod +x "$bin/sim"
for f in cmd dumpsys service am logcat; do ln -s sim "$bin/$f"; done

die() { echo "FAILED: $*" >&2; cat "$state/apply.log" >&2 || :; exit 1; }
wait_for() {
	local i=0
	until "$@"; do
		i=$((i+1))
		[ "$i" -lt 120 ] || die "timed out: $*"
		sleep 0.04
	done
}
echo 3 > "$SIM/mode"
echo 1 > "$SIM/boot"

# A boot grace period must not delay --watch. A disable during normal
# startup must prevent the apply even when Android already reports ready.
touch "$SIM/disable_while_waiting"
"$bb" sh "$mod/service.sh" || die "disabled during boot"
[ -e "$SIM/delayed" ] && [ ! -e "$state/apply.pending" ] || die "missing normal boot delay"
rm "$mod/disable" "$SIM/delayed" "$SIM/disable_while_waiting"

# Exercise customize.sh with a visible stock HAL and with the running
# module's patched HAL. The mock firmware is eligible, but a Binder reply
# cannot replace init state.
# shellcheck disable=SC2329 # Magisk callbacks called by the sourced installer
(
	MODPATH=$mod
	ui_print() { :; }
	abort() { echo "$*"; exit 1; }
	set_perm_recursive() { touch "$SIM/permissions"; }
	set_perm() { :; }
	for variant in stock patched; do
		echo "$variant" > "$SIM/visible_hal"
		pin=$(sha256sum "$SIM/visible_hal" | cut -d' ' -f1)
		cp "$mod/common/compat.sh" "$SIM/compat"
		cp "$mod/common/dtshd.sh" "$SIM/dtshd"
		sed -i "s|^HAL_$(echo "$variant" | tr a-z A-Z)_US=.*|HAL_$(echo "$variant" | tr a-z A-Z)_US=$pin|" "$mod/common/compat.sh"
		# The runtime tests cover the edits. Here check only when they run.
		cat >> "$mod/common/dtshd.sh" <<'PATCH'
patch_hal() { [ "$1" = "$AUDIO_HAL" ] && [ ! -e "$SIM/bad_patch" ] && echo x > "$2" && echo x >> "$SIM/patches"; }
PATCH
		: > "$SIM/patches"
		touch "$SIM/hide_service"
		if (. "$mod/customize.sh") > "$SIM/installer"; then die "installed without DroidAudio"; fi
		grep -q 'init.svc.droidaudio' "$SIM/installer" || die "wrong installer rejection"
		[ ! -e "$SIM/permissions" ] || die "installer changed permissions before rejecting"
		rm "$SIM/hide_service"
		(. "$mod/customize.sh") || die "failed eligible $variant installer"
		rm "$SIM/permissions"
		[ ! -e "$mod/hal/check.so" ] || die "installer kept its scratch HAL"
		if [ "$variant" = stock ]; then
			[ "$(wc -l < "$SIM/patches")" -eq 1 ] || die "installer skipped the patch check"
			touch "$SIM/bad_patch"
			if (. "$mod/customize.sh") > "$SIM/installer"; then die "installed with an unpatchable HAL"; fi
			grep -q 'Could not patch' "$SIM/installer" || die "wrong patch rejection"
			[ ! -e "$SIM/permissions" ] || die "installer changed permissions after a failed patch"
			rm "$SIM/bad_patch"
		else
			[ ! -s "$SIM/patches" ] || die "tried to patch the running module's HAL"
		fi
		mv "$SIM/compat" "$mod/common/compat.sh"
		mv "$SIM/dtshd" "$mod/common/dtshd.sh"
	done
	rm "$SIM/visible_hal"
)
echo "Installer checks passed for a stock HAL and an upgrade"
echo "test|$(sed -n 's/^versionCode=//p' "$mod/module.prop")" > "$state/failed_fingerprint"
"$bb" sh "$mod/action.sh" --diagnose > "$SIM/diagnosis" 2>/dev/null
grep -q 'Apply locked out:  yes' "$SIM/diagnosis" || die "lockout diagnostic"
[ -f "$state/failed_fingerprint" ] && [ ! -f "$SIM/writes" ] || die "diagnose mutated state"
"$bb" sh "$mod/action.sh" | grep -q 'Retry scheduled' || die "manual retry"
[ ! -e "$state/failed_fingerprint" ] && [ ! -e "$SIM/writes" ] || die "retry touched audio"

echo 1 > "$SIM/mode"
echo 3:auto > "$state/refresh.pending"
sed -i 's/^description=.*/description=Applied, but HAL Passthrough unconfirmed./' "$mod/module.prop"
"$bb" sh "$mod/action.sh" --diagnose > "$SIM/diagnosis" 2>/dev/null
grep -q 'Refresh pending:   yes' "$SIM/diagnosis" || die "missing pending refresh diagnostic"
[ -e "$state/refresh.pending" ] && [ ! -e "$SIM/writes" ] || die "diagnose completed refresh"
grep -q 'Passthrough unconfirmed' "$mod/module.prop" || die "diagnose changed module description"
"$bb" sh "$mod/action.sh" > "$SIM/diagnosis" 2>/dev/null
grep -q 'Restored Passthrough' "$SIM/diagnosis" || die "Action could not resume refresh"
[ ! -e "$state/refresh.pending" ] && [ "$(cat "$SIM/writes")" = 3 ] || die "Action retoggled Auto"
grep -q 'description=Active.*DTS Core' "$mod/module.prop" || die "stale description after Action"
rm "$SIM/writes"

"$bb" sh "$mod/service.sh" --watch "$boot" &
monitor=$!
wait_for test -s "$state/home.result"
grep -q 'No paused HDMI track' "$state/home.result" || die "restarted event stream unreadable"
[ "$(wc -l < "$SIM/logcat.starts")" = 2 ] || die "unexpected listener count"
"$bb" sh "$mod/action.sh" --diagnose > "$SIM/diagnosis" 2>/dev/null
grep -q 'Supervisor alive:  yes' "$SIM/diagnosis" || die "supervisor diagnostic"
grep -q 'Home listener:     yes' "$SIM/diagnosis" || die "listener diagnostic"
touch "$state/disable_home_recovery"
wait_for test ! -e "$state/listener.pids"
kill -0 "$monitor" || die "opt-out stopped HAL supervisor"
rm "$state/disable_home_recovery"
wait_for test -s "$state/listener.pids"
touch "$mod/disable"
wait_for test ! -e "$state/watcher.pid"
wait "$monitor"
[ ! -e "$state/home.pipe" ] && [ ! -e "$state/listener.pids" ] || die "leaked listener state"
while read -r child; do
	if kill -0 "$child" 2>/dev/null; then die "orphaned logcat"; fi
done < "$SIM/logcat.starts"
echo "Action retry, diagnostics, listener restart, opt-out and cleanup passed"

# The original files disappear before Android and Binder become available.
echo 0 > "$SIM/boot"
echo 2 > "$state/original_mode"
touch "$SIM/unavailable"
"$bb" sh "$mod/uninstall.sh"
[ ! -d "$state" ] && [ ! -e "$SIM/overlay" ] || die "early uninstall blocked"
mv "$mod" "$SIM/removed"
echo 1 > "$SIM/boot"
wait_for test -f "$SIM/attempted"
rm "$SIM/unavailable"
wait_for grep -qx 2 "$SIM/mode"
grep -q 'overlay disable' "$SIM/overlay" || die "overlay was not disabled"
mv "$SIM/removed" "$mod"
for mode in 0 1 2 4; do
	mkdir "$state"
	echo 1 > "$state/original_mode"
	echo "$mode" > "$SIM/mode"
	"$bb" sh "$mod/uninstall.sh"
	grep -qx "$mode" "$SIM/mode" || die "uninstall overrode mode $mode"
done
# A reinstall must win the race with a delayed restore.
mkdir "$state"
echo 0 > "$SIM/boot"
echo 3 > "$SIM/mode"
echo 1 > "$state/original_mode"
"$bb" sh "$mod/uninstall.sh"
mkdir "$state"
echo keep > "$state/new"
echo 1 > "$SIM/boot"
sleep 0.3
[ "$(cat "$state/new")" = keep ] && [ "$(cat "$SIM/writes")" = 2 ] || die "changed fresh install"
for original in 2 3; do
	mkdir -p "$state"
	echo "$original" > "$state/original_mode"
	echo 3 > "$state/refresh.pending"
	echo 1 > "$SIM/mode"
	"$bb" sh "$mod/uninstall.sh"
	grep -qx "$original" "$SIM/mode" || die "uninstall left temporary Automatic"
done
mkdir -p "$state"
echo 2 > "$state/original_mode"
echo 0:auto:100 > "$state/refresh.pending"
echo 1 > "$SIM/mode"
"$bb" sh "$mod/uninstall.sh"
grep -qx 0 "$SIM/mode" || die "uninstall lost newer PCM selection"
echo "Delayed uninstall, user modes and reinstall race passed"
