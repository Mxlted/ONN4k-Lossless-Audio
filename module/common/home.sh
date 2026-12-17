# Android 14, owner profile. A switch away from a player can leave its
# paused bitstream owning HDMI. Match the previous client, never an app list.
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
	if [ -n "${2:-}" ]; then
		[ "$current" != "$2" ]
	else
		[ "$current" = "$1" ] # Launcher diagnostic in Action.
	fi
}

paused_output() {
	local config=${HDMI_CONFIG:-/sys/class/amhdmitx/amhdmitx0/hdmitx_basic_config}
	{
		# Narrow the driver report to its input selector. Never log the raw dump.
		if [ -r "$config" ]; then
			"$BB" sed -n '/^audio source: /p' "$config" 2>/dev/null
		fi
		"$SYS/dumpsys" -t 4 media.audio_flinger 2>/dev/null
	} | "$BB" awk -v report="${1:-0}" -v allow_pcm="${2:-0}" -v candidates="${3:-0}" -f "$MODDIR/common/paused.awk"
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
	snapshot=$(paused_output "$1" 1 1)
	case "$snapshot" in
	"playing "*)
		if [ "$(client_package "${snapshot#playing }")" = "$2" ]; then
			echo "Skipped (active output)"
		else
			echo "Skipped (active HDMI bitstream)"
		fi
		return 0 ;;
	[0-9]*' '*) ;;
	*) printf '%s\n' "$snapshot"; return 0 ;;
	esac
	while IFS= read -r row; do
		owner=$(client_package "${row%% *}") || owner=
		[ -n "$owner" ] || { echo "Skipped (unknown client)"; return 0; }
		[ "$owner" = "$2" ] || continue
		[ -z "$selected" ] || { echo "Skipped (multiple paused HDMI tracks)"; return 0; }
		selected=$row
	done <<EOF
$snapshot
EOF
	printf '%s\n' "${selected:-Skipped (different client)}"
}

recover_paused_track() {
	# The private pipe carries the client identity only after the checks.
	# Include the bounded wait for a late pause in the helper lifetime.
	CLASSPATH="$MODDIR/common/PausedTrack.jar" "$BB" timeout 16 \
		"$SYS/app_process" /system/bin PausedTrack --handoff 2>> "$LOG"
}

check_seek_result() {
	local pid=$1 session=$2 pause=$3 home=$4 previous=$5 after first="" reply
	result="Seek requested, release unconfirmed"
	case "$pause" in ''|*[!0-9]*) return 0 ;; esac
	# A replacement port is normal. Only try PCM for the same client and
	# pause if two further observations confirm HDMI is still encoded.
	while :; do
		sleep 2
		after=$(paused_for_client 4 "$previous")
		case "$after" in
		PCM) result="Seek requested, HDMI reports PCM"; return 0 ;;
		"$pid $session "*) ;;
		*) return 0 ;;
		esac
		[ -z "$first" ] || break
		first=$after
	done
	[ "$first" = "$after" ] && [ "$(digital_mode_get)" = 3 ] && module_running &&
		[ ! -e "$STATE/disable_home_recovery" ] && home_foreground "$home" "$previous" &&
		[ "$(client_package "$pid")" = "$previous" ] || return 0
	if reply=$(printf '%s %s %s %s\n' "$pid" "$session" "$previous" "$pause" | recover_paused_track) &&
		[ "$reply" = pcm ]; then
		sleep 1
		after=$(paused_output 3)
		result="Seek fallback: ${after:-PCM requested, release unconfirmed}"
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
	local previous=$1 home=$2 first="" sample pid session key checks=0 quiet=0 delay limit=7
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
		if [ -n "$first" ] && [ "$(digital_mode_get)" != 3 ]; then
			home_result "Skipped (Passthrough not selected)"
			return 0
		fi
		home_foreground "$home" "$previous" || { home_result "Skipped (foreground changed or PiP)"; return 0; }
		sample=$(paused_for_client 2 "$previous")
		case "$sample" in
		"Skipped (active output)"|"No paused HDMI track"|"AudioFlinger unavailable")
			if [ "$checks" -lt "$((limit-1))" ] && { [ -z "$first" ] || [ "$sample" = "Skipped (active output)" ]; }; then
				quiet=0
				continue
			fi
			home_result "$sample"
			return 0 ;;
		[0-9]*' '*[0-9A-Fa-f]) ;;
		*) home_result "${sample:-AudioFlinger unavailable}"; return 0 ;;
		esac
		pid=${sample%% *}
		if [ -z "$first" ]; then
			first=$sample
			# Digest the PID, session, port and optional playback head.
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
	if [ "$quiet" != 2 ]; then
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
	printf '%s %s %s\n' "$pid" "$session" "$previous"
}

finish_home() {
	local home=$1 rc=$2 reply=$3 previous=$4 result pid session pause
	if [ "$rc" = 0 ]; then
		case "$reply" in
		"seek "*)
			read -r pid session pause <<EOF
${reply#seek }
EOF
			check_seek_result "$pid" "$session" "$pause" "$home" "$previous" ;;
		pcm)
			sleep 1
			result=$(paused_output 3)
			result=${result:-PCM requested, release unconfirmed} ;;
		*) result="Unexpected player helper response" ;;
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
	case "$1" in ''|*[!A-Za-z0-9_.]*|"$2") return 0 ;; esac
	[ ! -e "$STATE/disable_home_recovery" ] && module_enabled || return 0
	# Avoid starting a VM or waiting for a pause on ordinary app switches.
	# The two full samples below must still agree before any audio action.
	if [ "$(paused_output 5)" != candidate ]; then
		home_result "No paused HDMI track"
		return 0
	fi
	reply=$(check_home_candidate "$@" | recover_paused_track) || rc=$?
	finish_home "$2" "$rc" "$reply" "$1"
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

		if [ -n "$previous" ] && [ "$previous" != "$home" ]; then
			check_home "$previous" "$home" </dev/null
		fi
		previous=$current
	done
}
