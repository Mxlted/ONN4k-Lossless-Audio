# Android 14, owner profile. Only check audio after an app -> Home transition.
# Stremio keeps its TrueHD output open even after PlayerProxy.stop(). Only
# this tested app gets a session request, never a global key or app kill.
STREMIO=com.stremio.one
home_package() {
	# shellcheck disable=SC2016 # $1 is the package field in awk
	"$BB" timeout 5 "$SYS/cmd" package resolve-activity --brief --user 0 -a android.intent.action.MAIN \
		-c android.intent.category.HOME 2>/dev/null |
		"$BB" awk -F/ '/^[A-Za-z0-9_.]+\// {print $1; exit}'
}

foreground_package() {
	# shellcheck disable=SC2016 # $0 is the full awk input record
	"$SYS/dumpsys" -t 3 activity activities 2>/dev/null | "$BB" awk '
		/mode=pinned|mWindowingMode=pinned|mInPip=true|DUMP.*TIMEOUT/ { bad = 1 }
		/topResumedActivity=ActivityRecord/ {
			n++
			if (match($0, / u0 [A-Za-z0-9_.]+\//))
				app = substr($0, RSTART + 4, RLENGTH - 5)
		}
		END {if (n == 1 && !bad) print app}'
}

home_foreground() {
	local current
	current=$(foreground_package)
	[ -n "$current" ] || return 1
	# The Home event is the trigger. A fast launch of a second app must
	# not cancel a Stremio handoff. Returning to the player always does.
	[ "$current" = "$1" ] || { [ "${2:-}" = "$STREMIO" ] && [ "$current" != "$STREMIO" ]; }
}

paused_output() {
	"$SYS/dumpsys" -t 4 media.audio_flinger 2>/dev/null |
		"$BB" awk -v report="${1:-0}" -v allow_pcm="${2:-0}" -f "$MODDIR/common/paused.awk"
}

client_package() {
	[ -r "$PROC/$1/cmdline" ] || return 1
	tr '\000' '\n' < "$PROC/$1/cmdline" | head -n 1 | cut -d: -f1
}

recover_paused_track() {
	# A final Android playback configuration check rejects another player
	# or a resumed track. No activity history is passed to app_process.
	local timeout_seconds=6
	# The piped helper starts before the first sample. Include the bounded
	# backoff for a late pause in its lifetime.
	if [ "$1" = --stremio ]; then timeout_seconds=16; fi
	CLASSPATH="$MODDIR/common/PausedTrack.jar" "$BB" timeout "$timeout_seconds" \
		"$SYS/app_process" /system/bin PausedTrack "$@" 2>> "$LOG"
}

check_seek_result() {
	local pid=$1 session=$2 pause=$3 home=$4 after first=""
	result="Seek requested, release unconfirmed"
	case "$pause" in ''|*[!0-9]*) return 0 ;; esac
	# A new OFFLOAD port is normal. Stop only if two matching observations
	# show the same client's inactive output and HDMI is still encoded.
	while :; do
		sleep 2
		after=$(paused_output 4 1)
		case "$after" in
		PCM) result="Seek requested, HDMI reports PCM"; return 0 ;;
		"$pid $session "*) ;;
		*) return 0 ;;
		esac
		[ -z "$first" ] || break
		first=$after
	done
	[ "$first" = "$after" ] && [ "$(digital_mode_get)" = 3 ] && module_running &&
		[ ! -e "$STATE/disable_home_recovery" ] && home_foreground "$home" "$STREMIO" &&
		[ "$(client_package "$pid")" = "$STREMIO" ] || return 0
	# The helper also requires the original pause timestamp and a still
	# paused local session, with no playback by that UID since the check.
	if recover_paused_track "$pid" "$session" "$STREMIO" "$pause"; then
		sleep 2
		after=$(paused_output 3)
		result="Seek fallback: ${after:-Stop requested, release unconfirmed}"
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
	local previous="$1" home="$2" first="" sample pid session key rc=0 checks=0 quiet=0 handoff=0
	local delay limit=4
	[ -n "$previous" ] && [ "$previous" != "$home" ] || return 0
	if [ "$previous" = "$STREMIO" ]; then handoff=1; limit=7; fi
	# Check Stremio early and confirm a candidate promptly. If the player
	# is slow to pause, back off to the original two-second cadence.
	# Other players still wait for launcher sounds to finish.
	while [ "$checks" -lt "$limit" ]; do
		[ ! -e "$STATE/disable_home_recovery" ] || return 0
		checks=$((checks+1))
		delay=2
		if [ "$handoff" = 1 ]; then
			case "$quiet:$checks" in
			0:1) delay=0.75 ;; # Let the launcher finish taking focus.
			1:*|0:2) delay=0.25 ;;
			0:3) delay=0.5 ;;
			0:4) delay=1 ;;
			esac
		fi
		sleep "$delay" || return 0
		# These samples are read-only. During a fast handoff check the
		# enable flags here and verify every live mount before dispatch.
		if [ "$handoff" = 1 ]; then
			module_enabled || return 0
		else
			module_running || return 0
		fi
		[ ! -e "$STATE/disable_home_recovery" ] || return 0
		if [ -n "$first" ] && [ "$(digital_mode_get)" != 3 ]; then
			home_result "Skipped (Passthrough not selected)"
			return 0
		fi
		home_foreground "$home" "$previous" || { home_result "Skipped (foreground changed or PiP)"; return 0; }
		sample=$(paused_output 2 "$handoff")
		case "$sample" in
		"Skipped (active output)"|"No paused HDMI track"|"AudioFlinger unavailable")
			if [ "$checks" -lt "$((limit-1))" ] && { [ -z "$first" ] || [ "$sample" = "Skipped (active output)" ]; }; then
				quiet=0
				continue
			fi
			home_result "$sample"
			return 0 ;;
		[0-9]*' '*[0-9]) ;;
		*) home_result "${sample:-AudioFlinger unavailable}"; return 0 ;;
		esac
		pid=${sample%% *}
		if [ "$(client_package "$pid")" != "$previous" ]; then
			home_result "Skipped (different client)"
			return 0
		fi
		if [ -z "$first" ]; then
			first=$sample
			# Keep only a digest of the PID, session and port across listener restarts.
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
		quiet=$((quiet+1))
		[ "$quiet" -lt 2 ] || break
	done
	# Stremio already has foreground checks before both samples, a final
	# check after Binder and the live visibility checks in PausedTrack.
	if [ "$quiet" != 2 ] || { [ "$handoff" != 1 ] && ! home_foreground "$home" "$previous"; }; then
		home_result "Skipped (track or foreground changed)"
		return 0
	fi
	session=${first#* }
	session=${session%% *}
	# The final AudioFlinger and foreground dumps can take several seconds.
	# Revalidate before spending the cooldown or contacting a player.
	if [ "$(digital_mode_get)" != 3 ]; then
		home_result "Skipped (Passthrough not selected)"
		return 0
	fi
	module_running && [ ! -e "$STATE/disable_home_recovery" ] || return 0
	# The Binder call can block while the user returns to the paused app.
	if ! home_foreground "$home" "$previous" || [ "$(client_package "$pid")" != "$previous" ]; then
		home_result "Skipped (client or foreground changed)"
		return 0
	fi
	[ ! -e "$STATE/disable_home_recovery" ] && module_enabled && record_home_attempt "$key" || return 0
	if [ "$handoff" = 1 ]; then
		printf '%s %s\n' "$pid" "$session"
	else
		recover_paused_track "$pid" "$session" || rc=$?
		finish_home "$home" "$rc" ""
	fi
}

finish_home() {
	local home=$1 rc=$2 reply=$3 result pid session pause
	if [ "$rc" = 0 ]; then
		case "$reply" in
		"seek "*)
			read -r pid session pause <<EOF
${reply#seek }
EOF
			check_seek_result "$pid" "$session" "$pause" "$home" ;;
		*)
			sleep 2
			result=$(paused_output 3)
			result=${result:-Stop requested, release unconfirmed} ;;
		esac
	else
		case "$rc" in
		1) result="No eligible paused player or session" ;;
		2) result="Android player API unavailable" ;;
		3) return 0 ;; # No candidate. The shell already recorded the reason.
		*) result="Player helper failed or timed out" ;;
		esac
	fi
	home_result "$result"
	log "Home: $result"
}

check_home() {
	local reply rc=0
	if [ "$1" != "$STREMIO" ]; then
		check_home_candidate "$@"
		return
	fi
	[ ! -e "$STATE/disable_home_recovery" ] && module_enabled || return 0
	# One private pipe per Home event. Closing it without a match cancels
	# the helper. The original activity event pipe is never passed to Java.
	reply=$(check_home_candidate "$@" | recover_paused_track --stremio) || rc=$?
	finish_home "$2" "$rc" "$reply"
}

# wm_set_resumed_activity is [user,component,reason]. Listen to just this
# event; never poll app lists, save activity history or replay a log backlog.
read_activities() {
	local home previous="" current event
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

		if [ "$current" = "$home" ]; then
			check_home "$previous" "$home" </dev/null
		fi
		previous=$current
	done
}
