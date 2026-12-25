# shellcheck shell=busybox
# Simulate three patch sites without using vendor media files.
dd if=/dev/zero bs=69612 count=1 of="$AMLADECS" 2>/dev/null
for pair in 6490:4ff03060 64b6:0221 64be:18bf4bf68033; do
	hex2bin "${pair#*:}" | dd of="$AMLADECS" bs=1 seek="$((0x${pair%:*}))" conv=notrunc 2>/dev/null
done
touch "$DTS_LIB"
stage_dtshd || die "DTS pair rejected"
eq "$(bytes_at "$GEN_AMLADECS" $((0x64be)) 6)" 00bf00bf00bf
eq "$(bytes_at "$AMLADECS" $((0x64be)) 6)" 18bf4bf68033
cp "$AMLADECS" "$root/good"
printf 'X' | dd of="$AMLADECS" bs=1 seek=25744 conv=notrunc 2>/dev/null
if stage_dtshd; then die "accepted mismatched wrapper"; fi
cp "$root/good" "$AMLADECS"
echo "DTS wrapper checks passed"

# Build each supported HAL from a synthetic stock file. No vendor code needed.
for variant in ca us; do
	make_hal "$AUDIO_HAL" "$variant"
	cp "$AUDIO_HAL" "$root/expected"
	patch_expected "$root/expected" "$variant"
	stock=$(file_hash "$AUDIO_HAL")
	patched=$(file_hash "$root/expected")
	if [ "$variant" = ca ]; then
		HAL_STOCK_CA=$stock HAL_PATCHED_CA=$patched
	else
		HAL_STOCK_US=$stock HAL_PATCHED_US=$patched
	fi
	stage_hal || die "$variant HAL rejected"
	cmp "$GEN_HAL" "$root/expected" || die "wrong $variant HAL"
	eq "$(file_hash "$AUDIO_HAL")" "$stock"
	rm "$GEN_HAL"

	# An unknown build, a wrong result and a wrong byte at any site must all
	# leave nothing to mount. Repin the damaged copy to reach the byte checks.
	echo changed >> "$AUDIO_HAL"
	if stage_hal; then die "accepted unknown $variant HAL"; fi
	make_hal "$AUDIO_HAL" "$variant"
	if (HAL_PATCHED_CA=wrong HAL_PATCHED_US=wrong; stage_hal); then die "accepted wrong $variant result"; fi
	if [ "$variant" = ca ]; then sites='0x37413 0x7ab9a 0x86f22'; else sites='0x37413 0x7ab92 0x86f1a'; fi
	for site in $sites; do
		make_hal "$AUDIO_HAL" "$variant"
		put "$AUDIO_HAL" "$site" 00
		if (HAL_STOCK_CA=$(file_hash "$AUDIO_HAL"); HAL_STOCK_US=$HAL_STOCK_CA
			[ "$variant" = ca ] || HAL_STOCK_CA=other
			stage_hal); then die "accepted $variant HAL damaged at $site"; fi
	done
	make_hal "$AUDIO_HAL" "$variant"
	if (cp() { return 1; }; stage_hal); then die "accepted failed $variant copy"; fi
	[ ! -e "$GEN_HAL" ] && [ ! -e "$GEN_HAL.new" ] || die "left a rejected $variant HAL behind"
done
echo "HAL patch checks passed for both variants"

# Exercise real apply/rollback flow. Only eligibility and system I/O are mocked.
compat_check() { return 0; }
mkdir -p "$PROC/asound"
echo AMLAUGESOUND > "$PROC/asound/cards"
settings_overlay_compatible() { return 1; }
make_hal "$AUDIO_HAL" ca
echo '{}' > "$AML_CONFIG"
echo running > "$root/audioserver"
echo running > "$root/vendor.audio-hal"
echo running > "$root/droidaudio"
echo 800 > "$root/applied_pid"
echo 2 > "$root/mode"
echo false > "$root/$TRUEHD_PROP"
: > "$PROC/modules"
: > "$PROC/1/mounts"
run_apply() { (set +eu; apply_main boot1); }
clear_failure() { locked_out || die "missing firmware lock"; rm "$FAILED_BUILD"; }

for fault in wait-disable wait-remove sync-disable sync-remove sync-failure; do
	(
		marker=${fault#*-}
		: > "$root/stops"
		: > "$root/modes"
		case "$fault" in
		wait-*)
			touch "$root/hidden_droidaudio"
			sleep() {
				if [ "$1" = 2 ]; then
					touch "$MODDIR/$marker"
					rm -f "$root/hidden_droidaudio"
				fi
			} ;;
		sync-failure) sync() { return 1; } ;;
		sync-*)
			if [ "$marker" = remove ]; then echo 4 > "$ORIGINAL_MODE"; fi
			sync() { touch "$MODDIR/$marker"; } ;;
		esac
		if run_apply; then die "apply accepted $fault"; fi
		[ ! -s "$root/stops" ] && [ ! -s "$PROC/1/mounts" ] && [ ! -s "$root/modes" ] ||
			die "changed live stack after $fault"
		[ ! -e "$PENDING" ] && [ ! -e "$FAILED_BUILD" ] || die "guard left after $fault"
		if [ "$fault" = sync-remove ]; then
			eq "$(cat "$ORIGINAL_MODE")" 4
			rm "$ORIGINAL_MODE"
		else
			[ ! -e "$ORIGINAL_MODE" ] || die "leaked snapshot after $fault"
		fi
		if [ "$marker" != failure ]; then rm "$MODDIR/$marker"; fi
	)
done
(
	# Cancellation after the first stop must restart the stopped service.
	: > "$root/stops"
	: > "$root/starts"
	stop_for_apply() {
		STOP_REQUESTS="$1 $STOP_REQUESTS"
		stop_service "$1" || return 1
		touch "$MODDIR/remove"
	}
	if run_apply; then die "continued after removal"; fi
	eq "$(cat "$root/stops")" droidaudio
	eq "$(cat "$root/starts")" droidaudio
	[ ! -e "$PENDING" ] && [ ! -e "$FAILED_BUILD" ] && [ ! -e "$ORIGINAL_MODE" ] ||
		die "cancelled apply kept a guard"
	rm "$MODDIR/remove"
)
echo "Boot cancellation and failed persistence stop before mutation or unwind cleanly"

for fault in hidden_droidaudio stuck-droidaudio; do
	touch "$root/$fault"
	: > "$root/stops"
	if run_apply; then die "accepted $fault"; fi
	[ ! -e "$root/loaded" ] && [ ! -s "$PROC/1/mounts" ] || die "mutated before confirming DroidAudio"
	[ ! -e "$PENDING" ] && [ ! -e "$MODDIR/disable" ] || die "disabled after clean preflight"
	eq "$(cat "$root/audioserver")" running
	eq "$(cat "$root/vendor.audio-hal")" running
	if [ "$fault" = hidden_droidaudio ]; then
		[ ! -s "$root/stops" ] || die "stopped a service with no init visibility"
	else
		eq "$(cat "$root/stops")" droidaudio
	fi
	rm "$root/$fault"
	clear_failure
done
echo "Missing DroidAudio state and refused stop leave working audio untouched"
(
	# Removal while saving the layout must still take the rollback path.
	mv() {
		command mv "$@" || return 1
		if [ "$3" = "$STATE/active_layout" ]; then touch "$MODDIR/remove"; fi
	}
	if run_apply; then die "committed after removal"; fi
	[ -e "$MODDIR/remove" ] && [ ! -s "$PROC/1/mounts" ] && [ ! -e "$STATE/active_layout" ] ||
		die "layout survived cancelled commit"
	eq "$(cat "$root/mode")" 2
	[ ! -e "$PENDING" ] && [ ! -e "$FAILED_BUILD" ] || die "cancelled commit kept a guard"
	rm "$MODDIR/remove" "$root/loaded" "$root/unloaded"
	: > "$root/modes"
)
for fault in stuck-audioserver stuck-vendor.audio-hal; do
	touch "$root/$fault"
	: > "$root/stops"
	: > "$root/starts"
	if run_apply; then die "accepted $fault"; fi
	for service in droidaudio audioserver vendor.audio-hal; do eq "$(cat "$root/$service")" running; done
	if [ "$fault" = stuck-audioserver ]; then
		eq "$(tr '\n' ' ' < "$root/stops")" "droidaudio audioserver "
		eq "$(cat "$root/starts")" droidaudio
	else
		eq "$(tr '\n' ' ' < "$root/starts")" "audioserver droidaudio "
	fi
	[ ! -e "$root/loaded" ] && [ ! -s "$PROC/1/mounts" ] || die "changed files before all stops"
	[ ! -e "$ORIGINAL_MODE" ] && [ ! -e "$PENDING" ] && [ ! -e "$MODDIR/disable" ] || die "dirty early unwind"
	rm "$root/$fault"
	clear_failure
done
echo "Early stop refusals restore only stopped services before loading the helper"

# On jarvis2, init starts vendor.audio-hal again when audioserver stops.
# Reproduce both sides of the switch, including a repeated restart and the
# case where a purported new HAL is just the prematurely started process.
for timing in before after twice stale other; do
	: > "$root/stops"
	: > "$root/starts"
	: > "$root/modes"
	(
		# shellcheck disable=SC2329 # called by apply_main before insmod
		sleep() {
			if [ "$1" = 1 ] && [ ! -e "$root/bounced" ] &&
			   [ "$(cat "$root/vendor.audio-hal")" = stopped ] &&
			   { [ "$timing" = before ] || [ "$timing" = twice ]; }; then
				touch "$root/bounced"
				echo running > "$root/vendor.audio-hal"
				echo 810 > "$root/applied_pid"
			fi
		}
		# shellcheck disable=SC2329 # called after the last bind
		resetprop() {
			if [ "$1" = --delete ]; then rm -f "$root/$2"; return; fi
			echo "$2" > "$root/$1"
			if [ "$1" = "$FORCEDDP_PROP" ] && [ "$2" = false ] && [ "$timing" != before ]; then
				echo running > "$root/vendor.audio-hal"
				echo 812 > "$root/applied_pid"
				if [ "$timing" = stale ]; then touch "$root/reuse_pid"; fi
				if [ "$timing" = other ]; then echo running > "$root/audioserver"; fi
			fi
		}
		case "$timing" in
		before|after)
			run_apply || die "one queued HAL start ($timing) should recover"
			eq "$(grep -c '^vendor.audio-hal$' "$root/stops")" 2
			eq "$(wc -l < "$PROC/1/mounts")" 5
			eq "$(cat "$root/mode")" 3
			[ ! -e "$FAILED_BUILD" ] || die "spurious lockout" ;;
		twice|stale|other)
			if run_apply; then die "unsafe early start accepted ($timing)"; fi
			[ ! -s "$PROC/1/mounts" ] && [ ! -s "$root/modes" ] || die "dirty early restart rollback"
			clear_failure ;;
		esac
		[ ! -e "$root/redundant" ] && [ ! -e "$PENDING" ] && [ ! -e "$MODDIR/disable" ] || die "bad restart ($timing)"
	)
	rm -f "$root/bounced" "$root/reuse_pid" "$root/loaded" "$ORIGINAL_MODE" "$root/$FORCEDDP_PROP"
	echo 800 > "$root/applied_pid"
	echo 2 > "$root/mode"
	echo false > "$root/$TRUEHD_PROP"
	: > "$PROC/1/mounts"
	: > "$PROC/modules"
done
(
	# An old debug PID can briefly outlast init's running notification.
	seen=0
	# shellcheck disable=SC2329 # used in wait_audio
	sleep() {
		if [ "$1" = 2 ]; then
			seen=$((seen+1))
			if [ "$seen" = 2 ]; then echo 801 > "$root/applied_pid"; fi
		fi
	}
	wait_audio 800 || die "late HAL PID was not rechecked"
	eq "$READY_HAL" 801
	eq "$seen" 2
	echo 800 > "$root/applied_pid"
)
echo "Queued HAL restart, delayed PID, repeated restart and premature process rejection passed"

touch "$root/needs_droid"
: > "$root/starts"
run_apply || die "AudioFlinger needs DroidAudio"
eq "$(tr '\n' ' ' < "$root/starts")" "vendor.audio-hal audioserver droidaudio "
rm "$root/needs_droid" "$ORIGINAL_MODE" "$root/$FORCEDDP_PROP"
echo 2 > "$root/mode"
echo false > "$root/$TRUEHD_PROP"
: > "$PROC/1/mounts"
: > "$PROC/modules"
for service in vendor.audio-hal audioserver droidaudio; do
	: > "$root/starts"
	touch "$root/fail-first-$service"
	if run_apply; then die "ignored failed start of $service"; fi
	eq "$(tr '\n' ' ' < "$root/starts")" "vendor.audio-hal audioserver droidaudio vendor.audio-hal audioserver droidaudio "
	[ ! -e "$PENDING" ] && [ ! -s "$PROC/1/mounts" ] || die "failed restart rollback"
	clear_failure
done
: > "$root/stops"
: > "$root/starts"
echo 60 > "$root/slow_checks"
if run_apply; then die "ignored unavailable AudioFlinger"; fi
audio_ready || die "readiness simulation did not recover"
eq "$(cat "$root/droidaudio")" running
eq "$(grep -c '^droidaudio$' "$root/starts")" 2
[ ! -s "$PROC/1/mounts" ] && [ ! -s "$PROC/modules" ] && [ -e "$PENDING" ] || die "missing delayed-service guard"
rm "$root/slow_checks" "$MODDIR/disable" "$PENDING" "$ORIGINAL_MODE"
clear_failure
echo "All service starts attempted before readiness checks on apply and rollback"

touch "$root/label_error"
if run_apply; then die "ignored failed label"; fi
[ ! -e "$PENDING" ] && [ ! -s "$PROC/modules" ] || die "mutated during staging"
rm "$root/label_error"
locked_out || die "missing lockout after stage failure"
if run_apply; then die "retried failed firmware"; fi
grep -q 'Previous apply failed' "$MODDIR/module.prop" || die "missing retry instructions"
firmware=release2
if locked_out; then die "blocked a different firmware"; fi
firmware=release1
cp "$MODDIR/module.prop" "$root/before_version_change"
sed -i 's/^versionCode=.*/versionCode=9999/' "$MODDIR/module.prop"
if locked_out; then die "blocked a new module version"; fi
cp "$root/before_version_change" "$MODDIR/module.prop"
clear_failure
echo "foreign $DTS_LIB rw" > "$PROC/1/mounts"
if run_apply; then die "accepted conflicting decoder mount"; fi
eq "$(cat "$PROC/1/mounts")" "foreign $DTS_LIB rw"
: > "$PROC/1/mounts"
: > "$root/unmounted"
touch "$root/mount_error"
if run_apply; then die "ignored second bind failure"; fi
eq "$(head -n 1 "$root/unmounted")" "$AMLADECS"
eq "$(wc -l < "$root/unmounted")" 4
eq "$(cat "$root/audioserver")" running
eq "$(cat "$root/vendor.audio-hal")" running
[ ! -s "$PROC/1/mounts" ] && [ ! -s "$PROC/modules" ] || die "partial rollback"
rm "$root/mount_error"
clear_failure

# Interrupt just after the helper loads and after each successful bind.
touch "$root/interrupt_helper"
if run_apply; then die "ignored interrupt after helper load"; fi
grep -q 'apply interrupted' "$MODDIR/module.prop" || die "helper signal not delivered"
[ ! -s "$PROC/modules" ] && [ ! -e "$PENDING" ] || die "helper not rolled back"
rm "$root/interrupt_helper"
clear_failure
for target in "$AUDIO_HAL" "$POLICY" "$AML_CONFIG" "$AMLADECS" "$DTS_LIB"; do
	: > "$root/unmounted"
	echo "$target" > "$root/interrupt_mount"
	if run_apply; then die "ignored interrupt after $target"; fi
	grep -q 'apply interrupted' "$MODDIR/module.prop" || die "signal not delivered"
	eq "$(head -n 1 "$root/unmounted")" "$target"
	[ ! -s "$PROC/1/mounts" ] && [ ! -s "$PROC/modules" ] || die "interrupted rollback"
	[ ! -e "$PENDING" ] && [ ! -e "$MODDIR/disable" ] || die "clean rollback left guard"
	clear_failure
done
rm "$root/interrupt_mount"
for failure in foreign_race umount_error late_conflict; do
	touch "$root/$failure" "$root/mount_error"
	: > "$root/unmounted"
	: > "$root/starts"
	if run_apply; then die "ignored $failure"; fi
	if [ "$failure" = foreign_race ]; then
		eq "$(cat "$PROC/1/mounts")" "foreign $AMLADECS rw"
		if grep -Fxq "$AMLADECS" "$root/unmounted"; then die "unmounted a foreign file"; fi
	elif [ "$failure" = late_conflict ]; then
		eq "$(cat "$PROC/1/mounts")" "foreign $DTS_LIB rw"
		if grep -Fxq "$DTS_LIB" "$root/unmounted"; then die "unmounted a foreign decoder"; fi
	else
		mounted "$AMLADECS" || die "failed unmount not simulated"
	fi
	[ -e "$PENDING" ] && [ -e "$MODDIR/disable" ] || die "incomplete rollback lost guard"
	[ ! -s "$root/starts" ] || die "restarted audio with a mismatched DTS pair"
	for service in audioserver vendor.audio-hal droidaudio; do
		eq "$(getprop "init.svc.$service")" stopped
		echo running > "$root/$service"
	done
	: > "$PROC/1/mounts"
	: > "$PROC/modules"
	rm "$root/$failure" "$root/mount_error" "$PENDING" "$MODDIR/disable" "$ORIGINAL_MODE"
	clear_failure
done
echo "Interrupted mounts, ownership and incomplete rollback guard passed"

for target in "$AUDIO_HAL" "$DTS_LIB"; do
	echo "$target" > "$root/early_hal"
	: > "$root/starts"
	if run_apply; then die "accepted early HAL before $target"; fi
	[ -e "$root/started_early" ] && [ ! -e "$root/redundant" ] || die "start reused premature process"
	[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "early HAL rollback"
	eq "$(cat "$root/vendor.audio-hal")" running
	rm "$root/early_hal" "$root/started_early"
	clear_failure
done
touch "$root/reuse_pid"
if run_apply; then die "accepted the old HAL PID despite a reported stop"; fi
[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "HAL PID rollback"
rm "$root/reuse_pid"
clear_failure
for fault in removed replaced; do
	echo "$fault" > "$root/displaced"
	: > "$root/starts"
	if run_apply; then die "accepted $fault wrapper"; fi
	if [ "$fault" = removed ]; then
		[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "half-mounted DTS pair"
		eq "$(wc -l < "$root/starts")" 3
	else
		[ ! -s "$root/starts" ] && [ -e "$PENDING" ] && [ -e "$MODDIR/disable" ] || die "unsafe restart"
		eq "$(cat "$PROC/1/mounts")" "foreign $AMLADECS rw"
		: > "$PROC/1/mounts"
		for service in audioserver vendor.audio-hal droidaudio; do echo running > "$root/$service"; done
		rm "$PENDING" "$MODDIR/disable" "$ORIGINAL_MODE"
	fi
	rm "$root/displaced"
	clear_failure
done
if (
	# shellcheck disable=SC2329 # emulate wrapper loss after a successful restart
	services_stable() { sed -i "\|^dev $AMLADECS rw|d" "$PROC/1/mounts"; }
	run_apply
); then die "committed after wrapper disappeared at startup"; fi
[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "late mount rollback"
clear_failure
# Model a HAL process with a different root. PID 1 still sees every
# correct bind, but the process sees a stock decoder in its own namespace.
if (
	# shellcheck disable=SC2329 # establish a separate process view after start
	services_stable() {
		local view pair
		view="$PROC/$(service_pid vendor.audio-hal)/root"
		mkdir -p "$view$root"
		for pair in $BOUND; do ln -s "${pair%%:*}" "$view${pair#*:}"; done
		hal_view_matches || die "rejected matching process view"
		rm "$view$DTS_LIB"
		touch "$view$DTS_LIB"
	}
	run_apply
); then die "committed with stale decoder in HAL process"; fi
grep -q 'running HAL does not see' "$MODDIR/module.prop" || die "wrong process-view failure"
[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "process-view rollback"
clear_failure
echo "Early HAL starts, process reuse and displaced DTS wrapper checks passed"

# A still-live Binder endpoint does not prove a service stopped. Exercise
# individual refusals and the all-services refusal from the v2.5 review.
for stuck in stuck-droidaudio stuck-audioserver stuck-vendor.audio-hal stuck; do
	: > "$root/refused"
	: > "$root/unmounted"
	if (
		# shellcheck disable=SC2329 # called inside apply_main
		services_stable() { : > "$root/starts"; touch "$root/$stuck"; return 1; }
		run_apply
	); then die "ignored $stuck during rollback"; fi
	[ -e "$PENDING" ] && [ -e "$MODDIR/disable" ] || die "stop timeout cleared guard"
	[ ! -s "$root/starts" ] && [ ! -s "$root/unmounted" ] || die "mutated live audio after failed stop"
	[ -s "$root/refused" ] && [ -s "$PROC/modules" ] || die "missing refusal or live helper"
	if [ "$stuck" = stuck ]; then eq "$(wc -l < "$root/refused")" 3; fi
	# The reboot drops transient state.
	: > "$PROC/1/mounts"
	: > "$PROC/modules"
	for service in audioserver vendor.audio-hal droidaudio; do echo running > "$root/$service"; done
	echo false > "$root/$TRUEHD_PROP"
	echo 2 > "$root/mode"
	rm "$root/$stuck" "$root/$FORCEDDP_PROP" "$PENDING" "$MODDIR/disable" "$ORIGINAL_MODE"
	clear_failure
done
echo "Rollback requires all services stopped before cleanup and clean mounts before restart"

# Simulate a failed second property write after the first one succeeded.
if (
	# shellcheck disable=SC2329 # used inside apply_main
	resetprop() {
		[ "$1" != "$FORCEDDP_PROP" ] || return 1
		echo "$2" > "$root/$1"
	}
	run_apply
); then die "ignored failed property update"; fi
eq "$(cat "$root/$TRUEHD_PROP")" false
[ ! -f "$root/$FORCEDDP_PROP" ] || die "created an absent prop on rollback"
[ ! -s "$PROC/1/mounts" ] && [ ! -s "$PROC/modules" ] || die "mounts after property failure"
clear_failure

# A failed stability check must restore a previously absent prop and leave
# an existing kernel helper loaded.
echo 't9015rate 1' > "$PROC/modules"
# shellcheck disable=SC2329 # used inside apply_main
if (services_stable() { return 1; }; run_apply); then die "accepted unstable audio"; fi
eq "$(cat "$root/$TRUEHD_PROP")" false
[ ! -e "$root/$FORCEDDP_PROP" ] || die "invented property"
eq "$(cat "$root/mode")" 2
[ -s "$PROC/modules" ] && [ ! -s "$PROC/1/mounts" ] || die "ownership error"
[ ! -f "$ORIGINAL_MODE" ] || die "failed first apply looked like a successful install"
clear_failure
# A rejected first-install write leaves the same mode as before. It must
# still fail, unlike a distinct user choice arriving during readback.
touch "$root/refuse_mode"
if run_apply; then die "accepted a rejected Passthrough write"; fi
eq "$(cat "$root/mode")" 2
[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "rollback after rejection"
rm "$root/refuse_mode"
clear_failure

# Stale replies during an accepted first install must not trigger rollback.
for delay in 2 3 5; do
	: > "$root/modes"
	echo 1 > "$root/mode"
	echo "$delay" > "$root/delay-3"
	run_apply || die "slow first install with $delay stale reads"
	eq "$(cat "$root/mode")" 3
	eq "$(cat "$root/modes")" 3
	[ ! -e "$PENDING" ] && [ ! -e "$FAILED_BUILD" ] || die "slow write locked out"
	rm "$ORIGINAL_MODE" "$root/$FORCEDDP_PROP"
	echo false > "$root/$TRUEHD_PROP"
	: > "$PROC/1/mounts"
done
# If Passthrough arrives during rollback, wait for the queued restore, too.
echo 8 > "$root/delay-3"
echo 3 > "$root/delay-1"
echo 1 > "$root/mode"
: > "$root/modes"
if run_apply; then die "unbounded confirmation"; fi
eq "$(cat "$root/mode")" 1
eq "$(tr '\n' ' ' < "$root/modes")" "3 1 "
[ ! -e "$PENDING" ] && [ ! -e "$MODDIR/disable" ] && [ ! -e "$root/stale_reads" ] || die "late rollback failed"
rm "$root/delay-1" "$root/delay-3"
clear_failure
for delay in 8 16; do
	echo 0 > "$root/mode"
	echo "$delay" > "$root/delay-3"
	touch "$root/reset_mode" "$root/reject-0"
	: > "$root/modes"
	if run_apply; then die "late Passthrough accepted"; fi
	eq "$(cat "$root/mode")" 3
	eq "$(cat "$ORIGINAL_MODE")" 0
	eq "$(tr '\n' ' ' < "$root/modes")" "3 0 "
	[ -e "$PENDING" ] && [ -e "$MODDIR/disable" ] && [ ! -s "$PROC/1/mounts" ] || die "false rollback success"
	rm "$root/reject-0" "$MODDIR/disable" "$PENDING" "$ORIGINAL_MODE"
	clear_failure
	echo 0 > "$root/mode"
	if run_apply; then die "accepted late mode"; fi
	eq "$(cat "$root/mode")" 0
	[ ! -e "$root/stale_reads" ] && [ ! -e "$PENDING" ] || die "lost late restore"
	rm "$root/reset_mode" "$root/delay-3"
	clear_failure
done
echo "Rollback distinguishes pending Passthrough from an independent preference"
(
	# A request that never settles must not look like a clean restore
	# simply because readbacks continue to show the previous selection.
	echo 1 > "$root/mode"
	echo 100 > "$root/delay-3"
	if run_apply; then die "unresolved request accepted"; fi
	[ -e "$PENDING" ] && [ -e "$MODDIR/disable" ] && [ ! -s "$PROC/1/mounts" ] || die "unresolved write lost guard"
	eq "$(cat "$ORIGINAL_MODE")" 1
	rm "$root/delay-3" "$root/queued_mode" "$root/stale_reads" "$PENDING" "$MODDIR/disable" "$ORIGINAL_MODE"
	clear_failure
)
(
	echo 1 > "$root/mode"
	echo 4 > "$root/delay-3"
	: > "$root/modes"
	# shellcheck disable=SC2329 # user selects PCM while Passthrough is queued
	sleep() {
		if [ -f "$root/stale_reads" ] && [ ! -f "$root/changed" ]; then
			echo 0 > "$root/mode"
			touch "$root/changed"
		fi
	}
	run_apply || die "failed to settle independent PCM selection"
	eq "$(digital_mode_get)" 0
	eq "$(tr '\n' ' ' < "$root/modes")" "3 0 "
	[ ! -e "$root/stale_reads" ] && [ ! -e "$PENDING" ] || die "committed with stale request"
	rm "$root/delay-3" "$ORIGINAL_MODE" "$root/$FORCEDDP_PROP"
	echo false > "$root/$TRUEHD_PROP"
	: > "$PROC/1/mounts"
)
echo 2 > "$root/mode"
echo "Delayed first-install selection and late rollback confirmation passed"
run_apply || die "healthy boot failed"
eq "$(wc -l < "$PROC/1/mounts")" 5
eq "$(cat "$root/mode")" 3
eq "$(cat "$ORIGINAL_MODE")" 2
[ ! -e "$PENDING" ] || die "pending after success"
grep -q 'Active.*DTS-HD' "$MODDIR/module.prop" || die "incorrect status"

# The monitor must never call a half-installed or foreign pair DTS Core.
cp "$PROC/1/mounts" "$root/full_mounts"
for change in wrapper both hal foreign policy config missing_layout; do
	(
		. "$MODDIR/common/watch.sh"
		: > "$root/modes"
		echo AUTO > "$root/halmode"
		case "$change" in
		wrapper) sed -i "\|^dev $AMLADECS rw|d" "$PROC/1/mounts" ;;
		both) sed -i "\|^dev $AMLADECS rw|d;\|^dev $DTS_LIB rw|d" "$PROC/1/mounts" ;;
		hal) sed -i "\|^dev $AUDIO_HAL rw|d" "$PROC/1/mounts" ;;
		foreign) sed -i "\|^dev $AUDIO_HAL rw|s/^dev/foreign/" "$PROC/1/mounts" ;;
		policy) sed -i "\|^dev $POLICY rw|d" "$PROC/1/mounts" ;;
		config) sed -i "\|^dev $AML_CONFIG rw|d" "$PROC/1/mounts" ;;
		missing_layout) rm "$STATE/active_layout" ;;
		esac
		hal_tick
		grep -q 'mount mismatch' "$MODDIR/module.prop" || die "stale status for $change"
		if recover_bypass; then die "manual refresh with $change"; fi
		[ ! -s "$root/modes" ] && [ ! -e "$STATE/refresh.pending" ] || die "wrote with $change"
	)
	echo '1 1 1' > "$STATE/active_layout"
	cp "$root/full_mounts" "$PROC/1/mounts"
done
echo BYPASS > "$root/halmode"
echo "Displaced live files and missing layout block mode writes and Active status"
sed -i "\|^dev $AMLADECS rw|d" "$PROC/1/mounts"
update_output_status
grep -q 'mount mismatch' "$MODDIR/module.prop" || die "claimed Core for broken pair"
echo "foreign $AMLADECS rw" >> "$PROC/1/mounts"
update_output_status
grep -q 'mount mismatch' "$MODDIR/module.prop" || die "claimed HD for foreign pair"
cp "$root/full_mounts" "$PROC/1/mounts"
update_output_status
grep -q 'Active.*DTS-HD' "$MODDIR/module.prop" || die "missed restored pair"

# A hidden PID still has the stopped-state barrier. A stock DTS fallback
# needs both libraries unmounted, even when other configuration is complete.
(
	: > "$PROC/1/mounts"
	: > "$root/applied_pid"
	cp "$GEN_POLICY" "$root/complete_policy"
	POLICY=$root/complete_policy
	echo Passthrough_Audio_Config > "$root/complete_config"
	AML_CONFIG=$root/complete_config
	DTS_LIB=$root/no_decoder
	run_apply || die "legitimate Core fallback rejected"
	eq "$(wc -l < "$PROC/1/mounts")" 1
	grep -q 'Active.*DTS Core' "$MODDIR/module.prop" || die "missing Core fallback"
)
echo 900 > "$root/applied_pid"

# Match the ordinary post-apply handoff as well as the slow cases below.
(
	: > "$PROC/1/mounts"
	echo AUTO > "$root/halmode"
	run_apply || die "startup before supervisor recovery"
	grep -q 'Passthrough unconfirmed' "$MODDIR/module.prop" || die "premature BYPASS claim"
	touch "$root/accept_bypass"
	hal_pid=901
	hal_tick
	eq "$(hal_mode)" BYPASS
	grep -q 'description=Active.*DTS-HD MA' "$MODDIR/module.prop" || die "recovered HAL still unconfirmed"
	rm "$root/accept_bypass"
)
echo "Magisk description reflects immediate monitor recovery"

# A delayed Automatic may first appear after the setter and all immediate
# readbacks have returned 3. Keep ownership even across supervisor ticks.
(
	: > "$PROC/1/mounts"
	echo AUTO > "$root/halmode"
	run_apply || die "unconfirmed HAL startup"
	grep -q 'Passthrough unconfirmed' "$MODDIR/module.prop" || die "missing startup warning"
	touch "$root/accept_bypass" "$root/delay_auto"
	for delay in 1 5; do
		: > "$root/modes"
		echo AUTO > "$root/halmode"
		hal_pid=$((1000+delay))
		echo "$((5000+delay*200)).00 800.00" > "$PROC/uptime"
		# shellcheck disable=SC2329 # publish after stale readbacks
		sleep() {
			if [ "$delay" = 1 ] && [ -e "$root/queued" ]; then mv "$root/queued" "$root/mode"; fi
		}
		hal_tick
		for i in 1 2 3 4 5 6 7 8; do
			if [ "$delay" = 5 ] && [ "$i" = 5 ]; then
				refresh_pending || die "marker cleared on old Passthrough readback"
				mv "$root/queued" "$root/mode"
			fi
			hal_tick
		done
		eq "$(cat "$root/mode")" 3
		eq "$(hal_mode)" BYPASS
		eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
		[ ! -e "$STATE/refresh.pending" ] || die "delayed restore never finished"
		grep -q 'Active.*DTS-HD MA' "$MODDIR/module.prop" || die "stale Magisk status after recovery"
	done
	rm "$root/delay_auto" "$root/accept_bypass"
	: > "$PROC/1/mounts"
	run_apply || die "boot after delayed refresh"
	eq "$(cat "$root/mode")" 3
)
echo "Slow Automatic readback, confirmed BYPASS description and next boot passed"

# Power loss with Automatic still selected must not convert the temporary
# mode into the user's preference on the next boot.
echo AUTO > "$root/halmode"
touch "$root/interrupt_refresh"
if recover_bypass; then die "unexpected mid-refresh success"; fi
eq "$(cat "$root/mode")" 1
rm "$root/interrupt_refresh" "$root/binder_down"
: > "$PROC/1/mounts"
: > "$root/modes"
touch "$root/accept_bypass"
run_apply || die "boot after interrupted refresh failed"
eq "$(cat "$root/mode")" 3
eq "$(cat "$root/modes")" 3
eq "$(cat "$ORIGINAL_MODE")" 2
[ ! -e "$STATE/refresh.pending" ] || die "next boot left pending refresh"
rm "$root/accept_bypass"
echo 3 > "$STATE/refresh.pending"
echo 0 > "$root/mode"
: > "$PROC/1/mounts"
: > "$root/modes"
run_apply || die "boot with PCM after interrupted refresh"
eq "$(cat "$root/mode")" 0
[ ! -s "$root/modes" ] && [ ! -e "$STATE/refresh.pending" ] || die "overrode PCM after interrupted refresh"
echo 4:auto:100 > "$STATE/refresh.pending"
echo 1 > "$root/mode"
: > "$PROC/1/mounts"
run_apply || die "boot with late Automatic over Always"
eq "$(cat "$root/mode")" 4
eq "$(cat "$ORIGINAL_MODE")" 2
echo 0:3:100 > "$STATE/refresh.pending"
echo 3 > "$root/mode"
: > "$PROC/1/mounts"
run_apply || die "boot with late Passthrough over PCM"
eq "$(cat "$root/mode")" 0
eq "$(cat "$ORIGINAL_MODE")" 2
echo "Next boot recognizes interrupted Automatic and preserves explicit PCM or Always"

# The first post-write sleep precedes the old stability baseline.
(
	: > "$PROC/1/mounts"
	: > "$root/modes"
	echo 3 > "$root/mode"
	touch "$root/accept_bypass"
	# shellcheck disable=SC2329 # called during apply
	sleep() {
		if [ "$1" = 1 ] && [ -s "$root/modes" ] && [ ! -e "$root/flipped" ]; then
			touch "$root/flipped"
			echo 891 > "$root/applied_pid"
			echo 1 > "$root/mode"
			echo AUTO > "$root/halmode"
		fi
	}
	run_apply || die "single late HAL reset was not recovered"
	eq "$(cat "$root/mode")" 3
	eq "$(hal_mode)" BYPASS
	eq "$(tr '\n' ' ' < "$root/modes")" "3 3 "
	grep -q 'Active.*DTS-HD' "$MODDIR/module.prop" || die "stale post-reset status"
	rm "$root/accept_bypass" "$root/flipped"
)
echo "HAL restart in gap before stability polling restores Passthrough"
(
	: > "$PROC/1/mounts"
	: > "$root/modes"
	echo 3 > "$root/mode"
	# shellcheck disable=SC2329 # repeat once on each post-write wait
	sleep() {
		if [ "$1" = 1 ] && [ -s "$root/modes" ] && [ -s "$PROC/1/mounts" ]; then
			echo "$(( $(cat "$root/applied_pid") + 1 ))" > "$root/applied_pid"
			echo 1 > "$root/mode"
			echo AUTO > "$root/halmode"
		fi
	}
	if run_apply; then die "repeated HAL replacement committed"; fi
	eq "$(wc -l < "$root/modes")" 3
	[ ! -s "$PROC/1/mounts" ] && [ ! -e "$PENDING" ] || die "unstable HAL left modified files"
	clear_failure
)
echo "Repeated startup resets roll back after one retry"

# A user change during the stability window should be reported and kept,
# without rollback or a lockout on the next reboot.
for m in 0 1 2 4; do
	: > "$PROC/1/mounts"
	: > "$root/modes"
	echo 3 > "$root/mode"
	(
		waited=0
		# shellcheck disable=SC2329 # called by services_stable
		sleep() {
			if [ "$1" = 1 ]; then
				waited=$((waited+1))
				if [ "$waited" = 3 ]; then echo "$m" > "$root/mode"; fi
			fi
		}
		run_apply
	) || die "user change to $m triggered rollback"
	eq "$(cat "$root/mode")" "$m"
	eq "$(cat "$root/modes")" 3
	grep -q "Kept $(mode_name "$m")" "$MODDIR/module.prop" || die "stale final status"
	[ ! -e "$PENDING" ] && [ ! -e "$FAILED_BUILD" ] || die "preference change locked out firmware"
	eq "$(wc -l < "$PROC/1/mounts")" 5
done
# A new selection can also occur between the Binder write and readback.
echo 3 > "$root/mode"
echo 2 > "$root/concurrent_mode"
: > "$PROC/1/mounts"
run_apply || die "concurrent Manual selection rejected"
eq "$(cat "$root/mode")" 2
rm "$root/concurrent_mode"
# A deliberate Auto selection and an asynchronous reset in the same two
# seconds are indistinguishable. Test both against the same preference rule.
for cause in firmware user; do
	echo 3 > "$root/mode"
	echo BYPASS > "$root/halmode"
	: > "$root/modes"
	: > "$PROC/1/mounts"
	touch "$root/accept_bypass"
	(
		# shellcheck disable=SC2329 # called by start_audio
		sleep() {
			if [ "$1" = 2 ]; then
				echo 1 > "$root/mode"
				if [ "$cause" = firmware ]; then echo AUTO > "$root/halmode"; fi
			fi
		}
		run_apply
	) || die "settling Auto caused rollback"
	eq "$(cat "$root/mode")" 3
	eq "$(cat "$root/modes")" 3
	eq "$(hal_mode)" BYPASS
	rm "$root/accept_bypass"
done
echo "Startup reset policy and later user selections passed"

# A reset immediately at HAL startup follows the same rule.
touch "$root/hal_reset" "$root/accept_bypass"
for m in 3 0 2 4; do
	: > "$PROC/1/mounts"
	: > "$root/modes"
	echo "$m" > "$root/mode"
	run_apply || die "HAL reset failed for $m"
	eq "$(cat "$root/mode")" "$m"
	eq "$(cat "$root/modes")" "$m"
	if [ "$m" = 3 ]; then eq "$(hal_mode)" BYPASS; fi
done
rm "$root/hal_reset" "$root/accept_bypass"
echo "HAL startup reset restores the previous selection"

for m in 0 1 2 4; do
	: > "$PROC/1/mounts"
	: > "$root/modes"
	echo "$m" > "$root/mode"
	run_apply || die "boot with user mode $m failed"
	eq "$(cat "$root/mode")" "$m"
	eq "$(cat "$ORIGINAL_MODE")" 2
	[ ! -s "$root/modes" ] || die "unconditional Passthrough on reboot"
	grep -q "Kept $(mode_name "$m")" "$MODDIR/module.prop" || die "incorrect user mode status"
done
# Preserve PCM even if the vendor service resets its cache to Auto on restart.
: > "$PROC/1/mounts"
touch "$root/reset_mode"
echo 0 > "$root/mode"
run_apply || die "could not restore user PCM after service reset"
eq "$(cat "$root/mode")" 0
eq "$(cat "$root/modes")" 0
rm "$root/reset_mode"
# Upstream v2.2 left a staged HAL and log, but no original mode file.
: > "$PROC/1/mounts"
: > "$root/modes"
rm "$ORIGINAL_MODE"
log "DroidAudio mode set (was: Automatic, now: Passthrough)"
echo 1 > "$root/mode"
run_apply || die "v2.2 upgrade failed"
eq "$(cat "$root/mode")" 1
eq "$(cat "$ORIGINAL_MODE")" 1
[ ! -s "$root/modes" ] || die "changed v2.2 user mode"
echo 3 > "$root/mode"
echo boot1 > "$PENDING"
if run_apply; then die "accepted concurrent apply"; fi
[ ! -e "$MODDIR/disable" ] || die "same boot disabled"
echo older > "$PENDING"
if run_apply; then die "ignored previous interrupted boot"; fi
[ -e "$MODDIR/disable" ] || die "missing crash guard"
eq "$(cat "$root/mode")" 1
echo "Boot staging, rollback, ownership and crash guard passed"
