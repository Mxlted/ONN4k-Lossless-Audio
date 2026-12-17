# shellcheck shell=busybox
for marker in 1 9 1:auto:100 3:1:100 0:auto:010 3:auto: 3:auto:0:1 2:3:-1 2:3/1:100 2:3/0/2:100 2:3:11111111111; do
	echo "$marker" > "$STATE/refresh.pending"
	if refresh_pending; then die "accepted malformed refresh marker $marker"; fi
done
rm "$STATE/refresh.pending"
# Keep the last independent choice until a queued Automatic either lands
# or expires. Both Action and the poller share the same durable record.
for choice in 0 2 4; do
	(
		echo AUTO > "$root/halmode"
		echo 3 > "$root/mode"
		touch "$root/delay_auto"
		: > "$root/modes"
		hal_tick
		eq "$(cat "$STATE/refresh.pending")" "3:auto:100"
		echo 2 > "$root/mode"
		hal_tick
		echo "$choice" > "$root/mode"
		echo '135.0 0' > "$PROC/uptime"
		if recover_bypass; then die "Action reported BYPASS while waiting"; fi
		eq "$(cat "$STATE/refresh.pending")" "$choice:auto:100"
		eq "$(cat "$root/modes")" 1
		mv "$root/queued" "$root/mode"
		for i in 1 2 3 4 5 6 7 8; do hal_tick; done
		eq "$(cat "$root/mode")" "$choice"
		eq "$(tr '\n' ' ' < "$root/modes")" "1 $choice "
		[ ! -e "$STATE/refresh.pending" ] || die "settled selection still pending"
		grep -q "Kept $(mode_name "$choice")" "$MODDIR/module.prop" || die "stale selection"
		rm "$root/delay_auto"
		echo '100.0 0' > "$PROC/uptime"
	)
	for step in begin restore; do
		echo 3 > "$root/mode"
		if [ "$step" = restore ]; then
			echo 3 > "$STATE/refresh.pending"
			echo 1 > "$root/mode"
		fi
		: > "$root/modes"
		: > "$root/mount_checks"
		echo "$choice" > "$root/choose_during_check"
		if recover_bypass; then die "claimed BYPASS after $step selection"; fi
		eq "$(cat "$root/mode")" "$choice"
		[ ! -s "$root/modes" ] && [ ! -e "$STATE/refresh.pending" ] || die "stale $step write"
		rm "$root/choose_during_check"
	done
done
# Both the restore and the correction can be queued.
for choice in 0 2 4; do
	eq "$(refresh_preference "$choice:$choice/3:160" 3)" "$choice"
	for delay in immediate queued; do
		(
			echo AUTO > "$root/halmode"
			echo 3 > "$root/mode"
			echo 3 > "$root/delay-3"
			if [ "$delay" = queued ]; then echo 3 > "$root/delay-$choice"; fi
			: > "$root/modes"
			hal_tick
			eq "$(cat "$root/mode")" 1
			echo "$choice" > "$root/mode"
			for i in 1 2 3 4 5 6 7 8 9; do
				echo "$((100+15*i)).0 0" > "$PROC/uptime"
				hal_tick
			done
			eq "$(cat "$root/mode")" "$choice"
			eq "$(tr '\n' ' ' < "$root/modes")" "1 3 $choice "
			[ ! -e "$STATE/refresh.pending" ] || die "queued restore left journal"
			rm -f "$root/delay-3" "$root/delay-$choice"
			echo '100.0 0' > "$PROC/uptime"
		)
	done
done
: > "$root/modes"
echo 0:auto:100 > "$STATE/refresh.pending"
echo '190.0 0' > "$PROC/uptime"
echo 1 > "$root/mode"
hal_tick
[ ! -s "$root/modes" ] && [ ! -e "$STATE/refresh.pending" ] || die "claimed late user Auto"
echo '100.0 0' > "$PROC/uptime"
echo 3 > "$root/mode"
echo BYPASS > "$root/halmode"
echo "Late Automatic and last-moment changes preserve PCM, Manual and Always"

# Verify the mode toggle is conditional on both independent readings.
: > "$root/modes"
if recover_bypass; then die "unexpected mode toggle"; fi
echo AUTO > "$root/halmode"
echo 1 > "$root/mode"
if recover_bypass; then die "overrode user Auto"; fi
[ ! -s "$root/modes" ] || die "unexpected writes to DroidAudio"
echo 3 > "$root/mode"
(
	# shellcheck disable=SC2329 # used inside recover_bypass
	sleep() { echo BYPASS > "$root/halmode"; }
	recover_bypass || die "HAL refresh"
)
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
echo "Independent HAL and DroidAudio mode checks passed"

# HAL restarted but AudioFlinger, then Binder, then the dump aren't ready.
# Waiting longer than the old three-tick limit must cost zero mode writes.
echo running > "$root/audioserver"
echo running > "$root/vendor.audio-hal"
: > "$root/modes"
hal_tick
eq "$HAL_CHECKED" 123
hal_pid=124
echo AUTO > "$root/halmode"
echo stopped > "$root/audioserver"
for i in 1 2 3 4; do hal_tick; done
eq "$HAL_TRIES" 0
echo running > "$root/audioserver"
touch "$root/binder_down"
for i in 1 2 3 4; do hal_tick; done
eq "$HAL_TRIES" 0
rm "$root/binder_down"
echo UNKNOWN > "$root/halmode"
for i in 1 2 3 4; do hal_tick; done
eq "$HAL_TRIES" 0
echo AUTO > "$root/halmode"
mkdir "$STATE/refresh.lock"
hal_tick
eq "$HAL_TRIES" 0
rmdir "$STATE/refresh.lock"
[ ! -s "$root/modes" ] || die "wrote during startup"
touch "$root/accept_bypass"
hal_tick
eq "$HAL_CHECKED" 124
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
rm "$root/accept_bypass"
for m in 0 1 2 4; do
	hal_pid=$((hal_pid+1))
	echo "$m" > "$root/mode"
	echo AUTO > "$root/halmode"
	hal_tick
	eq "$HAL_CHECKED" "$hal_pid"
done
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
echo 3 > "$root/mode"
hal_pid=200
touch "$STATE/disable_hal_recovery"
hal_tick
eq "$HAL_CHECKED" ""
rm "$STATE/disable_hal_recovery"
: > "$root/modes"
echo 400.00 800.00 > "$PROC/uptime"
for i in 1 2 3 4 5 6; do hal_tick; done
eq "$HAL_TRIES" 3
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 1 3 1 3 "
echo 600.00 800.00 > "$PROC/uptime"
for i in 1 2 3 4; do hal_tick; done
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 1 3 1 3 "
hal_pid=""
echo BYPASS > "$root/halmode"
hal_tick
eq "$HAL_CHECKED" unknown
echo AUTO > "$root/halmode"
: > "$root/modes"
for i in 1 2 3; do hal_tick; done
[ ! -s "$root/modes" ] || die "polled too often without PID"
hal_tick
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
for i in 1 2 3 4 5 6; do hal_tick; done
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 1 3 1 3 "
echo BYPASS > "$root/halmode"
for i in 1 2 3 4; do hal_tick; done
eq "$HAL_TRIES" 0
echo "HAL delayed readiness, contention, retry limits and missing PID passed"

# Even a new PID on every tick cannot reset the rolling toggle budget.
# Exercise both failed refreshes and a fresh crash right after each success.
for kind in fail success; do
	: > "$root/modes"
	if [ "$kind" = success ]; then touch "$root/accept_bypass"; else hal_pid=300; fi
	if [ "$kind" = success ]; then seconds=1200; else seconds=800; fi
	for i in 1 2 3 4 5 6; do
		echo "$seconds.00 800.00" > "$PROC/uptime"
		seconds=$((seconds+15))
		hal_pid=$((hal_pid+1))
		echo AUTO > "$root/halmode"
		hal_tick
	done
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 1 3 1 3 "
	# The last PID remains eligible when the oldest attempt expires.
	echo "$((seconds+30)).00 800.00" > "$PROC/uptime"
	hal_tick
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 1 3 1 3 1 3 "
done
echo "Cross-PID HAL toggle limit and automatic retry after cooldown passed"

# Interrupt between setting Auto and restoring Passthrough. Subsequent
# ticks must resume the unfinished write, even on an already checked PID.
echo 1600.00 800.00 > "$PROC/uptime"
echo AUTO > "$root/halmode"
: > "$root/modes"
touch "$root/interrupt_refresh"
if recover_bypass; then die "lost Binder but reported success"; fi
eq "$(cat "$root/mode")" 1
[ -e "$root/journal_before_auto" ] && [ -f "$STATE/refresh.pending" ] || die "no durable refresh marker"
for i in 1 2 3 4; do hal_tick; done
eq "$(cat "$root/modes")" 1
rm "$root/interrupt_refresh" "$root/binder_down"
hal_tick
eq "$(cat "$root/mode")" 3
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
[ ! -e "$STATE/refresh.pending" ] || die "marker after completed refresh"
for m in 0 2 4 3; do
	echo 3 > "$STATE/refresh.pending"
	echo "$m" > "$root/mode"
	hal_tick
	[ ! -e "$STATE/refresh.pending" ] || die "stale refresh over mode $m"
	eq "$(cat "$root/mode")" "$m"
done
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
echo 1 > "$root/mode"
echo broken > "$STATE/refresh.pending"
if recover_bypass; then die "accepted malformed marker"; fi
eq "$(cat "$root/mode")" 1
echo 3 > "$STATE/refresh.pending"
: > "$root/modes"
touch "$root/refuse_mode"
for i in 1 2 3 4; do hal_tick; done
eq "$(cat "$root/modes")" 3
refresh_pending || die "lost pending state on refusal"
rm "$root/refuse_mode"
hal_tick
eq "$(tr '\n' ' ' < "$root/modes")" "3 3 "
[ ! -e "$STATE/refresh.pending" ] || die "restore did not complete after refusal"
rm "$root/accept_bypass"
echo 3 > "$root/mode"
hal_pid=123
echo BYPASS > "$root/halmode"
echo "Interrupted refresh, same-PID recovery and superseding user modes passed"

# Poll a visible, healthy PID at the same low frequency as a hidden one.
# Verify both the mismatch and a user selection made without a restart.
(
	echo 2000.00 800.00 > "$PROC/uptime"
	: > "$root/modes"
	touch "$root/accept_bypass"
	hal_tick
	eq "$HAL_CHECKED" "$hal_pid"
	echo AUTO > "$root/halmode"
	for i in 1 2 3; do hal_tick; done
	[ ! -s "$root/modes" ] || die "polled healthy PID too often"
	hal_tick
	eq "$(hal_mode)" BYPASS
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
	grep -q 'Active.*DTS Core' "$MODDIR/module.prop" || die "claimed missing DTS-HD pair"
	echo 1 > "$root/mode"
	echo AUTO > "$root/halmode"
	for i in 1 2 3 4; do hal_tick; done
	grep -q 'Kept Automatic' "$MODDIR/module.prop" || die "stale output mode"
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 "
)
echo "Unchanged HAL PID recheck, DTS Core status and user opt-out passed"

# Refuse every Passthrough restore, including the first one in a toggle.
# Even HAL restarts must not reset the limit on the same unfinished write.
(
	: > "$root/modes"
	echo 3 > "$root/mode"
	touch "$root/refuse_mode"
	i=0
	while [ "$i" -le 80 ]; do
		echo "$((3000+i*15)).00 800.00" > "$PROC/uptime"
		if [ "$i" = 12 ]; then hal_pid=888; fi
		hal_tick
		i=$((i+1))
	done
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 3 3 "
	refresh_pending || die "discarded failed refresh"
	grep -q 'refresh pending' "$MODDIR/module.prop" || die "pending restore not reported"
	rm "$root/refuse_mode"
	recover_bypass || die "manual recovery after exhaustion"
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 3 3 3 "
	[ ! -e "$STATE/refresh.pending" ] || die "manual retry left marker"
)
rm "$root/accept_bypass"
echo "Twenty minutes of restoration refusals capped, manual retry passed"

# An Action between the request and a late mode change must not clear
# the journal just because the old selection still reads Passthrough.
echo AUTO > "$root/halmode"
touch "$root/delay_auto"
: > "$root/modes"
if recover_bypass || recover_bypass; then die "accepted stale Passthrough readback"; fi
refresh_pending || die "Action lost the pending Automatic request"
mv "$root/queued" "$root/mode"
touch "$root/accept_bypass"
recover_bypass || die "Action failed after late Automatic"
eq "$(tr '\n' ' ' < "$root/modes")" "1 3 3 "
rm "$root/delay_auto" "$root/accept_bypass"
echo "Delayed Automatic survives an intervening Action"

# Reject exactly the first Automatic call. Both same-PID and replacement
# HALs must recover, and a later deliberate Automatic must stay selected.
for change_pid in 0 1; do
	(
		. "$MODDIR/common/watch.sh"
		echo AUTO > "$root/halmode"
		echo 3 > "$root/mode"
		: > "$root/modes"
		touch "$root/refuse_auto" "$root/accept_bypass"
		for i in $(seq 0 40); do
			echo "$((2000+i*15)).00 800.00" > "$PROC/uptime"
			if [ "$change_pid" = 1 ] && [ "$i" = 1 ]; then hal_pid=405; fi
			hal_tick
			if [ "$i" = 0 ] && refresh_pending; then die "refused Auto left a marker"; fi
		done
		eq "$(hal_mode)" BYPASS
		[ ! -e "$STATE/refresh.pending" ] || die "permanent Auto journal"
		echo 1 > "$root/mode"
		echo AUTO > "$root/halmode"
		for i in 1 2 3 4; do hal_tick; done
		eq "$(cat "$root/mode")" 1
		eq "$(tr '\n' ' ' < "$root/modes")" "1 1 3 "
	)
done
(
	. "$MODDIR/common/watch.sh"
	echo 3 > "$root/mode"
	: > "$root/modes"
	touch "$root/reject_parcel"
	for i in 1 2 3 4 5 6; do hal_tick; done
	eq "$(tr '\n' ' ' < "$root/modes")" "1 1 1 "
	[ ! -e "$STATE/refresh.pending" ] || die "Binder exception looked queued"
	rm "$root/reject_parcel"
)
(
	. "$MODDIR/common/watch.sh"
	: > "$root/modes"
	touch "$root/delay_auto"
	hal_tick
	if recover_bypass; then die "premature success on manual BYPASS"; fi
	eq "$(hal_mode)" BYPASS
	hal_tick
	refresh_pending || die "forgot queued Automatic after manual BYPASS"
	mv "$root/queued" "$root/mode"
	echo AUTO > "$root/halmode"
	hal_tick
	eq "$(hal_mode)" BYPASS
	eq "$(cat "$root/mode")" 3
	eq "$(tr '\n' ' ' < "$root/modes")" "1 3 3 "
	[ ! -e "$STATE/refresh.pending" ] || die "manual recovery never settled"
)
(
	. "$MODDIR/common/watch.sh"
	: > "$root/modes"
	echo AUTO > "$root/halmode"
	for i in $(seq 0 40); do
		echo "$((3000+i*15)).00 800.00" > "$PROC/uptime"
		hal_tick
	done
	eq "$(tr '\n' ' ' < "$root/modes")" "1 1 1 "
	[ ! -e "$STATE/refresh.pending" ] || die "unacknowledged Auto never expired"
	echo 1 > "$root/mode"
	hal_tick
	eq "$(cat "$root/mode")" 1
)
rm "$root/delay_auto" "$root/queued" "$root/accept_bypass"
echo BYPASS > "$root/halmode"
echo "Rejected, silently ignored and late Automatic requests passed"
(
	. "$MODDIR/common/watch.sh"
	: > "$root/modes"
	echo 3 > "$root/mode"
	echo AUTO > "$root/halmode"
	cp "$PROC/uptime" "$root/previous_uptime"
	echo '100.0 0' > "$PROC/uptime"
	touch "$root/reject-1" "$root/lose_reads"
	hal_tick
	[ -f "$root/binder_down" ] && [ ! -e "$STATE/refresh.pending" ] || die "refusal survived read outage"
	hal_tick
	rm "$root/reject-1" "$root/lose_reads" "$root/binder_down"
	echo 1 > "$root/mode"
	echo '205.0 0' > "$PROC/uptime"
	hal_tick
	eq "$(cat "$root/modes")" 1
	eq "$(cat "$root/mode")" 1
	# An unobserved, ignored request cannot claim a choice at the deadline.
	for age in 89 90 105; do
		echo "3:auto:100" > "$STATE/refresh.pending"
		echo "$((100+age)).0 0" > "$PROC/uptime"
		echo 1 > "$root/mode"
		hal_tick
		if [ "$age" = 89 ]; then eq "$(cat "$root/mode")" 3; else eq "$(cat "$root/mode")" 1; fi
		[ ! -e "$STATE/refresh.pending" ] || die "unfinished pending state"
	done
	mv "$root/previous_uptime" "$PROC/uptime"
	echo BYPASS > "$root/halmode"
)
echo "Explicit refusal, offline reads and refresh deadline preserve later user choices"
