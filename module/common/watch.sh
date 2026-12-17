# One supervisor owns the HAL poll and both ends of the Home event stream.
HAL_CHECKED=
HAL_PENDING=
HAL_TRIES=0
HAL_RECENT=
HAL_RESUME_WAIT=0
HAL_RESUME_TRIES=0
HAL_RECHECK=0
LOGCAT_PID=
READER_PID=
LISTENER_BACKOFF=1
LISTENER_WAIT=0
LISTENER_AGE=0
PIPE=$STATE/home.pipe

# At most three automatic toggles in any two minutes, even if every
# attempt succeeds and the HAL immediately crashes with a new PID.
hal_budget_available() {
	local now=$1 stamp kept="" count=0
	for stamp in $HAL_RECENT; do
		if [ $((now-stamp)) -lt 120 ]; then
			kept="$kept $stamp"
			count=$((count+1))
		fi
	done
	HAL_RECENT=$kept
	[ "$count" -lt 3 ]
}

# A pending restore has its own finite budget, including the first write
# inside a new toggle. It belongs to the journal, independent of HAL PID.
record_restore() {
	if ! refresh_pending; then
		HAL_RESUME_WAIT=0 HAL_RESUME_TRIES=0
	elif [ "$1" = 3 ]; then
		HAL_RESUME_TRIES=$((HAL_RESUME_TRIES+1))
		HAL_RESUME_WAIT=3
		if [ "$HAL_RESUME_TRIES" -ge 3 ]; then
			log "HAL monitor: Passthrough restore retries exhausted, use Action to retry"
		fi
	fi
	update_output_status
}

hal_tick() {
	local pid mode actual expected now result=0 request=resume
	if [ -e "$STATE/disable_hal_recovery" ] || [ "$(getprop init.svc.vendor.audio-hal)" != running ]; then
		HAL_CHECKED="" HAL_PENDING="" HAL_TRIES=0
		return 0
	fi
	expected=$(service_pid vendor.audio-hal) || expected=
	pid=${expected:-unknown}
	if [ "$pid" != "$HAL_PENDING" ]; then
		HAL_PENDING=$pid HAL_CHECKED="" HAL_TRIES=0 HAL_RECHECK=0
		sleep 2
	elif [ "$pid" = "$HAL_CHECKED" ] && ! refresh_pending; then
		# A HAL can reset to AUTO without changing PID. Recheck even a
		# previously healthy process about once a minute.
		HAL_RECHECK=$((HAL_RECHECK+1))
		[ "$HAL_RECHECK" -ge 4 ] || return 0
		HAL_RECHECK=0
	fi

	# A PID can precede AudioFlinger, DroidAudio and a readable HAL dump
	# by many ticks. Only actual mode changes count against the limits.
	refresh_allowed "$expected" && audio_ready && mode=$(digital_mode_get) || return 0
	if refresh_pending; then
		# Completing our own temporary Auto selection takes priority over
		# the toggle limits. Back off if a live service rejects the restore.
		HAL_CHECKED=
		if [ "$HAL_RESUME_TRIES" -ge 3 ] || [ "$HAL_RESUME_WAIT" -gt 0 ]; then
			request=observe
			if [ "$HAL_RESUME_WAIT" -gt 0 ]; then HAL_RESUME_WAIT=$((HAL_RESUME_WAIT-1)); fi
			[ "$mode" != 1 ] || return 0
		fi
		recover_bypass "$expected" "$request" || result=$?
		[ "$result" != 2 ] || return 0
		record_restore "$result"
		if [ "$result" = 0 ]; then
			log "HAL monitor: finished interrupted Passthrough refresh"
			HAL_CHECKED=$pid HAL_TRIES=0 HAL_RECHECK=0
		fi
		return 0
	fi
	HAL_RESUME_WAIT=0 HAL_RESUME_TRIES=0
	if [ "$mode" != 3 ]; then
		set_output_status "$mode" ""
		HAL_CHECKED=$pid HAL_TRIES=0
		return 0
	fi
	actual=$(hal_mode)
	if [ "$actual" = BYPASS ]; then
		set_output_status "$mode" "$actual"
		HAL_CHECKED=$pid HAL_TRIES=0
		return 0
	fi
	if [ "$actual" != AUTO ] || [ "$HAL_TRIES" -ge 3 ]; then
		set_output_status "$mode" "$actual"
		return 0
	fi
	HAL_CHECKED=
	if ! now=$(uptime_seconds) || ! hal_budget_available "$now"; then
		set_output_status "$mode" "$actual"
		return 0
	fi
	recover_bypass "$expected" || result=$?
	[ "$result" != 2 ] || return 0
	record_restore "$result"
	HAL_RECENT="$HAL_RECENT $now"
	if [ "$result" = 0 ]; then
		log "HAL monitor: BYPASS restored"
		HAL_CHECKED=$pid HAL_TRIES=0
		return 0
	fi
	HAL_TRIES=$((HAL_TRIES+1))
	log "HAL monitor: BYPASS unconfirmed ($HAL_TRIES/3)"
	if [ "$HAL_TRIES" -ge 3 ]; then
		HAL_CHECKED=$pid
		log "HAL monitor: retries exhausted for this HAL, use Action to retry"
	fi
}

# Signal only children of this shell. Never take a PID to kill from a state file.
child_alive() {
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null &&
		[ "$(awk '/^PPid:/ {print $2}' "$PROC/$1/status" 2>/dev/null)" = "$$" ]
}

stop_listener() {
	local child
	for child in "$LOGCAT_PID" "$READER_PID"; do
		[ -n "$child" ] || continue
		if child_alive "$child"; then kill "$child" 2>/dev/null || :; fi
		wait "$child" 2>/dev/null || :
	done
	LOGCAT_PID="" READER_PID=
	rm -f "$PIPE" "$STATE/listener.pids"
}

listener_tick() {
	if [ -e "$STATE/disable_home_recovery" ]; then
		[ -z "$LOGCAT_PID" ] || stop_listener
		LISTENER_WAIT=0 LISTENER_BACKOFF=1
		return 0
	fi
	if [ -n "$LOGCAT_PID" ]; then
		if child_alive "$LOGCAT_PID" && child_alive "$READER_PID"; then
			LISTENER_AGE=$((LISTENER_AGE+1))
			if [ "$LISTENER_AGE" -ge 4 ]; then LISTENER_BACKOFF=1; fi
			return 0
		fi
		stop_listener
		log "Home listener exited, retrying with backoff"
		LISTENER_WAIT=$((LISTENER_BACKOFF-1))
		if [ "$LISTENER_BACKOFF" -lt 16 ]; then LISTENER_BACKOFF=$((LISTENER_BACKOFF*2)); fi
	fi
	if [ "$LISTENER_WAIT" -gt 0 ]; then
		LISTENER_WAIT=$((LISTENER_WAIT-1))
		return 0
	fi
	rm -f "$PIPE"
	mkfifo -m 600 "$PIPE" || { log "Cannot create Home event pipe"; LISTENER_WAIT=4; return 0; }
	"$SYS/logcat" -b events -v raw -T 1 -s wm_set_resumed_activity:I > "$PIPE" 2>/dev/null &
	LOGCAT_PID=$!
	read_activities < "$PIPE" &
	READER_PID=$!
	LISTENER_AGE=0
	write_marker "$STATE/listener.pids" "$LOGCAT_PID $READER_PID"
}

watch_services() {
	trap 'exit 0' TERM INT
	trap 'stop_listener; rm -f "$STATE/watcher.pid"' EXIT
	write_marker "$STATE/watcher.pid" "$1 $$" || exit 1
	log "Monitoring audio services and Home events"
	while check_running; do
		listener_tick
		hal_tick
		sleep 15
	done
}
