# DroidAudio output selection and recovery. watch.sh owns retry limits.
parse_mode() {
	# The first Parcel word is Binder status. Reject exceptions even if
	# the error payload contains what looks like a valid mode.
	tr '\t\r\n' '   ' | sed -n 's/^[^()]*Parcel( *\(0x00000000: *\)\{0,1\}00000000  *0000000\([0-4]\)[ )].*/\2/p'
}

digital_mode_get() {
	local reply mode
	reply=$("$BB" timeout 4 "$SYS/service" call "$DROIDAUDIO" 22 2>/dev/null) || return 1
	mode=$(printf '%s\n' "$reply" | parse_mode)
	[ -n "$mode" ] && printf '%s\n' "$mode"
}

# Distinguish an explicit rejection (1) from a timeout or lost reply (2).
# A successful transaction is only a request. Confirm the actual mode separately.
request_mode() {
	local reply status rc=0
	reply=$("$BB" timeout 4 "$SYS/service" call "$DROIDAUDIO" 21 i32 "$1" s16 "" 2>/dev/null) || rc=$?
	case "$rc" in 0) ;; 1) return 1 ;; *) return 2 ;; esac
	# service can print a Binder exception and still exit successfully.
	status=$(printf '%s\n' "$reply" | tr '\t\r\n' '   ' |
		sed -n 's/^[^()]*Parcel( *\(0x00000000: *\)\{0,1\}\([[:xdigit:]]\{8\}\)[ )].*/\2/p')
	[ -z "$status" ] || [ "$status" = 00000000 ]
}

digital_mode_set() {
	request_mode "$1" && [ "$(digital_mode_get)" = "$1" ]
}

mode_name() {
	case "$1" in
	0) echo PCM ;; 1) echo Automatic ;; 2) echo Manual ;;
	3) echo Passthrough ;; 4) echo Always ;; *) echo unknown ;;
	esac
}

# After Automatic lands, a single mode records what to restore. While a
# write is queued, store preference:request:uptime. A correction uses
# target/from so stale reads of the previous request cannot change preference.
refresh_state() {
	local phase since request
	[ -f "$STATE/refresh.pending" ] || return 1
	phase=$(cat "$STATE/refresh.pending") || return 1
	case "$phase" in
	[0234]|3:auto) ;;
	[0234]:*:*)
		request=${phase#*:}
		case "${request%:*}" in auto|[0234]|[0234]/[0234]) ;; *) return 1 ;; esac
		since=${phase##*:}
		case "$since" in ''|*[!0-9]*|0?*|???????????*) return 1 ;; esac ;;
	*) return 1 ;;
	esac
	printf '%s\n' "$phase"
}

refresh_pending() {
	refresh_state >/dev/null
}

# A reboot can interrupt a write on either side of a correction.
refresh_preference() {
	local request=${1#*:}
	request=${request%:*}
	case "$2" in
	1|"${request%/*}"|"${request#*/}") printf '%s\n' "${1%%:*}" ;;
	*) return 1 ;;
	esac
}

# An unmarked PCM/Auto/Manual/Always selection belongs to the user.
# Uninstall passes the journal captured before removing the state directory.
restore_mode() {
	local saved=$1 pending=${2:-} mode preferred
	case "$saved" in 0|1|2|3|4) ;; *) return 0 ;; esac
	mode=$(digital_mode_get) || return 1
	if [ -n "$pending" ] && preferred=$(refresh_preference "$pending" "$mode"); then
		# An independent selection supersedes the original install snapshot.
		[ "$preferred" = 3 ] || saved=$preferred
	elif [ "$mode" != 3 ]; then
		return 0
	fi
	[ "$mode" = "$saved" ] || digital_mode_set "$saved"
}

hal_mode() {
	"$SYS/dumpsys" -t 4 media.audio_flinger 2>/dev/null |
		sed -n 's/.*digital_audio_mode[[:space:]]*:[[:space:]]*\([A-Z_][A-Z_]*\).*/\1/p' | head -n 1
}

# Allow a queued vendor write to catch up. During rollback, our own
# earlier request cannot count as an independent user preference.
confirm_selection() {
	local desired=$1 previous=$2 i=0
	CONFIRMED_MODE=
	while [ "$i" -lt 6 ]; do
		if CONFIRMED_MODE=$(digital_mode_get); then
			[ "$CONFIRMED_MODE" != "$desired" ] || return 0
			[ "$CONFIRMED_MODE" = "$previous" ] || [ "$CONFIRMED_MODE" = "${3:-}" ] || return 0
		fi
		i=$((i+1))
		if [ "$i" -lt 6 ]; then sleep 1; fi
	done
	return 1
}

# The user switched to a third mode while our first write was still in
# flight. If it lands late, put back the most recent independent choice.
settle_preference() {
	local current i=0
	while [ "$i" -lt 12 ]; do
		sleep 1
		same_processes || return 1
		current=$(digital_mode_get) || return 1
		if [ "$current" = "$REQUESTED_MODE" ]; then
			MODE_OUTSTANDING=0
			request_mode "$OLD_MODE" || log "User mode restore unconfirmed"
			confirm_selection "$OLD_MODE" "$current"
			return $?
		fi
		OLD_MODE=$current CONFIRMED_MODE=$current
		i=$((i+1))
	done
	return 0
}

rollback_selection() {
	local current i=0
	# An intermediate Auto after restarting DroidAudio is not proof that
	# a queued write has run. Wait for the exact request before undoing it.
	while [ "$i" -lt 12 ]; do
		if current=$(digital_mode_get); then
			if [ "$MODE_OUTSTANDING" = 0 ] || [ "$current" = "$REQUESTED_MODE" ]; then break; fi
			case "$current" in 0|2|4) OLD_MODE=$current ;; esac
		fi
		sleep 1
		i=$((i+1))
	done
	if [ "$i" = 12 ]; then
		log "Cannot confirm that the original mode request settled"
		return 1
	fi
	[ "$current" != "$OLD_MODE" ] || return 0
	# PCM, Manual or Always selected during rollback belong to the user.
	case "$current" in 0|2|4) [ "$current" = "$REQUESTED_MODE" ] || return 0 ;; esac
	request_mode "$OLD_MODE" || log "Rollback mode request unconfirmed"
	confirm_selection "$OLD_MODE" "$current" "$REQUESTED_MODE" || return 1
	sleep 1
	current=$(digital_mode_get) || return 1
	[ "$current" = "$CONFIRMED_MODE" ] || [ "$current" = "$OLD_MODE" ]
}

# With arguments the caller is the supervisor. Check its PID observation
# again under the lock, including after syncing the marker to disk.
refresh_allowed() {
	check_running || return 1
	[ "$#" -gt 0 ] || return 0
	[ ! -e "$STATE/disable_hal_recovery" ] &&
		{ [ -z "$1" ] || [ "$(service_pid vendor.audio-hal)" = "$1" ]; }
}

# Only a confirmed return to BYPASS counts as a successful refresh.
finish_refresh() {
	rm -f "$STATE/refresh.pending" || exit 1
	[ "$1" = 3 ] && [ "$(hal_mode)" = BYPASS ] && exit 0
	exit 1
}

# The return write can itself be queued. Keep a competing user selection
# through the monitor's backoff, just as for the initial Automatic request.
restore_selection() {
	local expected=$1 target=$2 rc=0 mode first now preferred=$2 value
	shift 2
	[ "${2:-}" != observe ] || exit 2
	refresh_allowed "$@" || exit 2
	now=$(uptime_seconds) || exit 1
	mode=$(digital_mode_get) || exit 1
	[ "$mode" = "$expected" ] || finish_refresh "$mode"
	request_mode "$target" || rc=$?
	first=$(digital_mode_get) || first=
	sleep 1
	mode=$(digital_mode_get) || mode=
	if [ "$rc" != 1 ] && [ "$first" != "$target" ]; then
		for value in "$first" "$mode"; do
			case "$value" in
			''|1|"$target"|"$expected") ;;
			*) preferred=$value ;;
			esac
		done
		if [ "$mode" != "$target" ] || [ "$preferred" != "$target" ]; then
			[ "$expected" = 1 ] || target="$target/$expected"
			write_marker "$STATE/refresh.pending" "$preferred:$target:$now" || log "Could not record queued restore"
			exit 3
		fi
	fi
	[ -n "$mode" ] && [ "$mode" != "$expected" ] || exit 3
	finish_refresh "$mode"
}

# A later choice changes the restore target without extending the deadline.
await_selection() {
	local phase=$1 mode=$2 fresh=$3 request since now label preferred
	shift 3
	preferred=${phase%%:*}
	label=${phase#*:}
	label=${label%:*}
	request=${label%/*}
	[ "$label" != auto ] || request=1
	now=$(uptime_seconds) || exit 1
	since=${phase##*:}
	[ "$since" != auto ] || since=$now
	# An observed temporary Automatic still needs restoration even after
	# a long outage. The deadline only limits ownership of unobserved writes.
	if [ "$request" != 1 ] && [ "$mode" = 1 ]; then
		restore_selection 1 "$preferred" "$@"
	fi
	if [ "$now" -lt "$since" ] || [ $((now-since)) -ge 90 ]; then
		log "Ending wait for unobserved output request"
		finish_refresh "$mode"
	fi
	while [ "$mode" != "$request" ]; do
		[ "$mode" = "${label#*/}" ] || preferred=$mode
		if [ "$phase" != "$preferred:$label:$since" ]; then
			write_marker "$STATE/refresh.pending" "$preferred:$label:$since" || exit 1
		fi
		if [ "$fresh" = 1 ]; then
			sleep 1
			fresh=0
			mode=$(digital_mode_get) || exit 1
			[ "$mode" != "$preferred" ] || exit 1
			continue
		fi
		# Action can reassert the current Passthrough setting while Auto
		# is still outstanding. Do not forget that outstanding request.
		if [ "$#" = 0 ] && [ "$request" = 1 ] && [ "$mode" = 3 ] && [ "$(hal_mode)" != BYPASS ]; then
			refresh_allowed || exit 2
			mode=$(digital_mode_get) || exit 1
			if [ "$mode" != 3 ]; then continue; fi
			digital_mode_set 3 || log "Manual Passthrough request unconfirmed"
		fi
		exit 1
	done
	[ "$mode" != "$preferred" ] || finish_refresh "$mode"
	if [ "$request" = 1 ]; then
		write_marker "$STATE/refresh.pending" "$preferred" || exit 1
	fi
	restore_selection "$mode" "$preferred" "$@"
}

# Return 2 when skipped, 1 without confirmed BYPASS, 3 on an outstanding
# restore write. Only watch.sh schedules retries and charges the budgets.
recover_bypass() (
	local mode fresh=0 rc=0 phase now
	mkdir "$STATE/refresh.lock" 2>/dev/null || exit 2
	trap 'rmdir "$STATE/refresh.lock" 2>/dev/null || :' EXIT
	trap 'exit 1' HUP INT TERM
	refresh_allowed "$@" || exit 2
	if ! phase=$(refresh_state); then
		[ -z "${2:-}" ] || exit 2
		[ "$(hal_mode)" = AUTO ] && [ "$(digital_mode_get)" = 3 ] || exit 2
		now=$(uptime_seconds) || exit 2
		phase="3:auto:$now"
		write_marker "$STATE/refresh.pending" "$phase" || exit 2
		if ! sync || [ "$(hal_mode)" != AUTO ] || ! refresh_allowed "$@" ||
		   [ "$(digital_mode_get)" != 3 ]; then
			rm -f "$STATE/refresh.pending"
			exit 2
		fi
		fresh=1
		request_mode 1 || rc=$?
		if [ "$rc" = 1 ]; then
			# Only an explicit refusal rules out a late Automatic.
			rm -f "$STATE/refresh.pending"
			exit 1
		fi
		log "HAL in AUTO with Passthrough selected, refreshing output mode"
	fi

	mode=$(digital_mode_get) || exit 1
	case "$phase" in
	*:*) await_selection "$phase" "$mode" "$fresh" "$@" ;;
	*) [ "$mode" = 1 ] || finish_refresh "$mode"
	   restore_selection 1 "$phase" "$@" ;;
	esac
)

# Apply, the monitor and Action all use live mount and output observations.
# Avoid rewriting module.prop on every periodic check.
set_output_status() {
	local mode=$1 actual=$2 status hd=0
	check_running || return 0
	if dts_pair_ready; then hd=1; elif ! dts_pair_absent; then hd=invalid; fi
	if [ "$hd" = invalid ]; then
		status="DTS library mount mismatch. Disable the module and reboot"
	elif refresh_pending; then
		status="Applied. Output refresh pending. Check Magisk Action"
	elif [ "$mode" != 3 ]; then
		status="Applied. Kept $(mode_name "$mode"). Select Passthrough in Action for lossless audio"
	elif [ "$actual" != BYPASS ]; then
		status="Applied, but HAL Passthrough unconfirmed. Check Magisk Action"
	elif [ "$hd" = 1 ]; then
		status="Active. TrueHD/Atmos + DTS-HD MA passthrough"
	else
		status="Active. TrueHD/Atmos + DTS Core (DTS-HD unavailable)"
	fi
	set_status "$status. Log: $LOG" || log "Could not update module description"
}

update_output_status() {
	local mode actual=""
	if refresh_pending; then
		set_output_status "" ""
	elif mode=$(digital_mode_get); then
		if [ "$mode" = 3 ]; then actual=$(hal_mode); fi
		set_output_status "$mode" "$actual"
	fi
}
