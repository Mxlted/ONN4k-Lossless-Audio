# Android 14, owner profile. A switch away from a player can leave its
# paused bitstream owning HDMI. Match the previous client, never an app list.
home_package() {
	# shellcheck disable=SC2016 # $1 is the package field in awk
	"$BB" timeout 5 "$SYS/cmd" package resolve-activity --brief --user 0 -a android.intent.action.MAIN \
		-c android.intent.category.HOME 2>/dev/null |
		"$BB" awk -F/ '/^[A-Za-z0-9_.]+\// {print $1; exit}'
}

# A failed dumpsys can still print plausible rows. Pass its failure to
# the parser even on shells where a pipeline returns only awk's status.
home_dump() {
	"$SYS/dumpsys" -t "$@" 2>/dev/null || printf '\nDUMP FAILED\n'
}

foreground_package() {
	# shellcheck disable=SC2016 # $0 is the full awk input record
	home_dump 3 activity activities | "$BB" awk '
		/mode=pinned|mWindowingMode=pinned|mInPip=true|DUMP.*TIMEOUT|^DUMP FAILED$/ { bad = 1 }
		/topResumedActivity=ActivityRecord/ {
			n++
			if (match($0, / u0 [A-Za-z0-9_.]+\//))
				app = substr($0, RSTART + 4, RLENGTH - 5)
		}
		END {if (n == 1 && !bad) print app}'
}

away_from_player() {
	local current
	current=$(foreground_package)
	[ -n "$current" ] && [ "$current" != "$1" ]
}

paused_output() {
	local config=${HDMI_CONFIG:-/sys/class/amhdmitx/amhdmitx0/hdmitx_basic_config}
	{
		# Pass check_home's first snapshot privately to the final comparison.
		if [ "${3:-}" = handoff ]; then printf '%s\n' "${switch_probe:-}"; fi
		# Narrow the driver report to its input selector. Never log the raw dump.
		if [ -r "$config" ]; then
			"$BB" sed -n '/^audio source: /p' "$config" 2>/dev/null
		fi
		home_dump 4 media.audio_flinger
	} | "$BB" awk -v report="${1:-single}" -v allow_pcm="${2:-0}" -v candidates="${3:-0}" -f "$MODDIR/common/paused.awk"
}

client_package() {
	[ -r "$PROC/$1/cmdline" ] || return 1
	tr '\000' '\n' < "$PROC/$1/cmdline" | head -n 1 | cut -d: -f1
}

# The other player can remain paused for the entire round trip. Wait for
# the previous player to pause, but leave a new bitstream alone. Never
# guess between two tracks in the same app or an unidentified client.
paused_for_client() {
	local snapshot row owner selected=""
	snapshot=$(paused_output "$1" 1 "${3:-1}")
	case "$snapshot" in
	"playing "*)
		if [ "$(client_package "${snapshot#playing }")" = "$2" ]; then
			echo busy
		else
			echo destination
		fi
		return 0 ;;
	[0-9]*' '*) ;;
	*) printf '%s\n' "$snapshot"; return 0 ;;
	esac
	while IFS= read -r row; do
		owner=$(client_package "${row%% *}") || owner=
		[ -n "$owner" ] || { echo unknown; return 0; }
		[ "$owner" = "$2" ] || continue
		[ -z "$selected" ] || { echo multiple; return 0; }
		selected=$row
	done <<EOF
$snapshot
EOF
	printf '%s\n' "${selected:-different}"
}

# Keep the parser protocol independent of diagnostic wording. Numeric rows
# are PID, session, port and (when present) the playback head. Never log them.
home_reason() {
	case "$1" in
	busy) echo "Skipped (active output)" ;;
	destination) echo "Skipped (active HDMI bitstream)" ;;
	unknown) echo "Skipped (unknown client)" ;;
	multiple) echo "Skipped (multiple paused HDMI tracks)" ;;
	different) echo "Skipped (different client)" ;;
	missing) echo "No paused HDMI track" ;;
	pcm) echo "HDMI already reports PCM" ;;
	active_bitstream) echo "Another HDMI bitstream is active" ;;
	released) echo "Silent track, HDMI reports PCM" ;;
	encoded) echo "Silent track, HDMI still reports a bitstream" ;;
	unconfirmed) echo "PCM requested, release unconfirmed" ;;
	[0-9]*) echo "Skipped (track changed)" ;;
	*) echo "AudioFlinger unavailable" ;;
	esac
}

passthrough_selected() {
	local mode
	if ! mode=$(digital_mode_get); then
		result="Skipped (mode unavailable)"
		return 1
	fi
	if [ "$mode" != 3 ]; then
		result="Skipped (Passthrough not selected)"
		return 1
	fi
}

# The HAL can still report BYPASS after the user selects PCM. Read the
# actual selection again after the last, potentially slow, audio dump.
send_handoff() {
	local previous=$1 track=$2 pause=${3:-} stage=initial current session result
	[ -z "$pause" ] || stage=retry
	current=$(paused_for_client "$stage" "$previous" handoff)
	case "$current" in
	"$track|"*) ;;
	*) home_result "$(home_reason "$current")"; return 0 ;;
	esac
	passthrough_selected || { home_result "$result"; return 0; }
	if ! module_enabled || ! helper_loaded || [ -e "$STATE/disable_home_recovery" ]; then
		home_result "Skipped (recovery unavailable)"
		return 0
	fi
	session=${track#* }
	printf '%s %s %s%s\n%s\n' "${track%% *}" "${session%% *}" "$previous" "${pause:+ $pause}" "${current#*|}"
}

recover_paused_track() {
	CLASSPATH="$MODDIR/common/PausedTrack.jar" "$BB" timeout 16 \
		"$SYS/app_process" /system/bin PausedTrack --handoff 2>> "$LOG"
}

# Warm the VM only during the final snapshot and readback. Initial and
# post-seek requests share the same checks and private pipe.
dispatch_handoff() {
	local previous=$1 track=$2 reply rc=0 result
	passthrough_selected || { home_result "$result"; return 1; }
	if ! module_running || [ -e "$STATE/disable_home_recovery" ]; then
		home_result "Skipped (recovery unavailable)"
		return 1
	fi
	if ! away_from_player "$previous" || [ "$(client_package "${track%% *}")" != "$previous" ]; then
		home_result "Skipped (client or foreground changed)"
		return 1
	fi
	reply=$(send_handoff "$@" | recover_paused_track) || rc=$?
	case "$rc" in
	3) return 1 ;; # The shell already recorded the veto.
	4) home_result "Skipped (new playback)"; return 1 ;;
	esac
	printf '%s:%s\n' "$rc" "$reply"
}

check_seek_result() {
	local pid=$1 session=$2 pause=$3 previous=$4 after first="" reply
	result="Seek requested, release unconfirmed"
	case "$pause" in ''|*[!0-9]*) return 0 ;; esac
	# A replacement port is normal. Only try PCM for the same client and
	# pause if two further observations confirm HDMI is still encoded.
	while :; do
		sleep 2
		after=$(paused_for_client retry "$previous")
		case "$after" in
		pcm) result="Seek requested, HDMI reports PCM"; return 0 ;;
		"$pid $session "*) ;;
		*) return 0 ;;
		esac
		[ -z "$first" ] || break
		first=$after
	done
	[ "$first" = "$after" ] || return 0
	reply=$(dispatch_handoff "$previous" "$first" "$pause") || return 1
	if [ "$reply" = 0:pcm ]; then
		sleep 1
		after=$(paused_output result)
		result="Seek fallback: $(home_reason "${after:-unconfirmed}")"
	else
		result="Seek requested, fallback cancelled or unavailable"
	fi
}

home_result() {
	# Store just the latest decision. No client IDs, activity history or titles.
	if [ ! -r "$STATE/home.result" ] || [ "$(cat "$STATE/home.result")" != "$1" ]; then
		write_marker "$STATE/home.result" "$1"
	fi
}

recent_home_attempts() {
	[ -r "$STATE/home.attempt" ] || return 0
	# shellcheck disable=SC2016 # awk fields are the uptime and digest
	"$BB" awk -v now="$1" 'NF == 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9a-f]+$/ &&
		length($2) == 64 && now >= $1 && now - $1 < 30' "$STATE/home.attempt"
}

# With no key, Action reports whether *any* track has a recent attempt.
home_cooling_down() {
	local now
	now=$(uptime_seconds) || return 0
	recent_home_attempts "$now" | grep -q " ${1:-}"
}

record_home_attempt() {
	local now
	now=$(uptime_seconds) || return 1
	{ recent_home_attempts "$now" && printf '%s %s\n' "$now" "$1"; } > "$STATE/home.attempt.new" &&
		mv -f "$STATE/home.attempt.new" "$STATE/home.attempt"
}

check_home_candidate() {
	local previous=$1 first="" sample key checks=0 quiet=0 delay limit=7 result
	while [ "$checks" -lt "$limit" ]; do
		[ ! -e "$STATE/disable_home_recovery" ] || return 0
		checks=$((checks+1))
		delay=2
		case "$quiet:$checks" in
		0:1) delay=0.75 ;;
		1:*|0:2) delay=0.25 ;;
		0:3) delay=0.5 ;;
		0:4) delay=1 ;;
		esac
		sleep "$delay" || return 0
		module_enabled || return 0
		[ ! -e "$STATE/disable_home_recovery" ] || return 0
		if [ -n "$first" ] && ! passthrough_selected; then
			home_result "$result"
			return 0
		fi
		away_from_player "$previous" || { home_result "Skipped (foreground changed or PiP)"; return 0; }
		sample=$(paused_for_client initial "$previous")
		case "$sample" in
		busy|missing|unavailable)
			if [ "$checks" -lt "$((limit-1))" ] && { [ -z "$first" ] || [ "$sample" = busy ]; }; then
				quiet=0
				continue
			fi
			home_result "$(home_reason "$sample")"
			return 0 ;;
		[0-9]*' '*[0-9A-Fa-f]) ;;
		*) home_result "$(home_reason "$sample")"; return 0 ;;
		esac
		if [ -z "$first" ]; then
			first=$sample
			key=$(printf '%s' "$first" | "$BB" sha256sum | cut -d' ' -f1)
			[ "${#key}" -eq 64 ] || return 0
			if home_cooling_down "$key"; then
				home_result "Skipped (recent attempt for this track)"
				return 0
			fi
		elif [ "$sample" != "$first" ]; then
			home_result "Skipped (track changed)"
			return 0
		fi
		if [ "$quiet" = 1 ]; then
			printf '%s %s\n' "$key" "$first"
			return 0
		fi
		quiet=1
	done
	home_result "Skipped (track or foreground changed)"
}

check_home() {
	local previous=$1 candidate reply result pid session pause switch_probe
	case "$previous" in ''|*[!A-Za-z0-9_.]*|"$2") return 0 ;; esac
	[ ! -e "$STATE/disable_home_recovery" ] && module_enabled || return 0
	# Avoid starting a VM or waiting for a pause on ordinary app switches.
	switch_probe=$(paused_output probe)
	case "$switch_probe" in
	candidate|candidate\ *) ;;
	*) home_result "No paused HDMI track"; return 0 ;;
	esac
	candidate=$(check_home_candidate "$previous")
	[ -n "$candidate" ] || return 0
	reply=$(dispatch_handoff "$previous" "${candidate#* }") || return 0
	case "$reply" in
	[012]:*) record_home_attempt "${candidate%% *}" || log "Home: could not record cooldown" ;;
	esac
	case "$reply" in
	0:"seek "*)
		read -r pid session pause <<EOF
${reply#0:seek }
EOF
		check_seek_result "$pid" "$session" "$pause" "$previous" || return 0 ;;
	0:pcm)
		sleep 1
		result=$(paused_output result)
		result=$(home_reason "${result:-unconfirmed}") ;;
	0:*) result="Unexpected player helper response" ;;
	1:*) result="No eligible paused player or session" ;;
	2:*) result="Android player API unavailable" ;;
	*) result="Player helper failed or timed out" ;;
	esac
	home_result "$result"
	log "Home: $result"
}

# wm_set_resumed_activity is [user,component,reason]. Listen to just this
# event; never poll app lists, save activity history or replay a log backlog.
read_activities() {
	local home previous current event
	# Android's cmd package forwards stdin over Binder. With the Magisk
	# event FIFO on fd 0 the transaction fails, even as root. Only read
	# events from that pipe, never hand it to Android commands.
	home=$(home_package </dev/null)
	[ -n "$home" ] || { home_result "No default launcher"; return 1; }
	# The listener can start halfway through a movie, with no prior event.
	previous=$(foreground_package </dev/null)
	while IFS= read -r event; do
		module_enabled && [ ! -e "$STATE/disable_home_recovery" ] || break
		case "$event" in
		'--------- beginning of events') continue ;;
		'[0,'*/*) current=${event#*,}; current=${current%%/*} ;;
		*) previous=""; continue ;;
		esac
		case "$current" in ''|*[!A-Za-z0-9_.]*) previous=""; continue ;; esac
		[ "$current" != "$previous" ] || continue

		check_home "$previous" "$home" </dev/null
		previous=$current
	done
}
