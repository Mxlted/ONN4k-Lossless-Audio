# Shared bits for customize.sh, service.sh, action.sh and apply.sh.
#
# Only the two pinned HAL builds and the verified kernel/codec pairs are supported.

SUPPORTED_BUILDS="
jarvis2|5.15.196-android14-11-g3d26c188ef7e-ab14657224|a8d99a85c38e78a7850ae25aa0f29b5f8545d1cf7011f5d73e496b9e1e0e324a
jarvis2|5.15.196-android14-11-g3d26c188ef7e-ab14657224|98a914e0fa1b3755d4caf1db1912f5e7f4eb1e9923f5891786b503c6e3941c43
"

# Audio HAL builds we have patched. The CA and US boxes ship different HAL builds, so the patched
# HAL must match the stock one exactly (otherwise we would mount the wrong build).
HAL_STOCK_CA=139a5fd567cddfb726669d0d4296817ebed4b17495c5af18e04064d184cb58e0
HAL_STOCK_US=bc26b0cda948f2021b35c7c2f95ced32809babc9bedc30a8e817deee2e91b228
HAL_PATCHED_CA=2aaf74134edcf544c396540c1ae6a2b554a97a1c3c09f633ea5b02745ce82638
HAL_PATCHED_US=5a9b8238a36f332eaa11a43130a210b7b26f68b388c5fc590f29c90bf8032b79
# earlier v2.0/v2.1-dev patched builds (patch 3 variants), still recognised if one is mounted
HAL_OLD_CA=f56c5262a1efb5c2d1c70e9380958a24058e3580cdbd2e27284895969dc84a14
HAL_OLD_US=1e11233be59f7cc91693dddb0c7a9898c9a017c71316cf61679a2454e09cc409

T9015_KO=/vendor/lib/modules/amlogic-snd-codec-t9015.ko
AUDIO_HAL=/vendor/lib/hw/audio.primary.amlogic.so
POLICY=/odm/etc/audio_policy_configuration.xml
AML_CONFIG=/vendor/etc/aml_audio_config.json

TRUEHD_PROP=ro.vendor.platform.is.aml_truehd_passthrough
FORCEDDP_PROP=ro.vendor.platform.is.forceddp

AML_CONFIG_STOCK_SHA256=f960a9910e66cf3ff63ba8794c3ffa7b7e7c469d0cff356c9a6b83eb03daeafe

TVSETTINGS_APK=/system_ext/priv-app/TvSettingsTwoPanel/TvSettingsTwoPanel.apk
TVSETTINGS_SHA256=d633d85309b584a60a8c8335b197a75c2a71447675eff9559b61afaf11d163ce
OVERLAY_PKG=com.onn.truehd.settingsoverlay
SOUND_ACTIVITY=com.droidlogic.tv.settings/.SoundActivity

COMPAT_REASON=""

BB=/data/adb/magisk/busybox
SYS=/system/bin
STATE=/data/adb/onn_lossless
LOG=$STATE/apply.log
PENDING=$STATE/apply.pending
ORIGINAL_MODE=$STATE/original_mode
FAILED_BUILD=$STATE/failed_fingerprint
PROC=/proc
SECTIONS=/sys/module/amlogic_snd_codec_t9015/sections

log() {
	if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ]; then
		tail -n 200 "$LOG" > "$LOG.tmp.$$" && mv "$LOG.tmp.$$" "$LOG"
	fi
	printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"
}

set_status() {
	local text
	grep -Fxq "description=$1" "$MODDIR/module.prop" && return 0
	text=$(printf '%s' "$1" | sed 's/[&|\\]/\\&/g')
	sed -i "s|^description=.*|description=$text|" "$MODDIR/module.prop" || return 1
	log "status: $1"
}

# Apply, the monitor and Action all use live mount and output observations.
# Avoid rewriting module.prop on every periodic check.
set_output_status() {
	local mode=$1 actual=$2 status hd=0
	check_running || return 0
	if dts_pair_ready; then hd=1; elif ! dts_pair_absent; then hd=invalid; fi
	if [ "$hd" = invalid ]; then
		status="DTS library mount mismatch. Disable the module and reboot"
	elif refresh_pending; then
		status="Applied. Passthrough refresh pending. Check Magisk Action"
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

write_marker() {
	printf '%s\n' "$2" > "$1.new" && mv -f "$1.new" "$1"
}

build_key() {
	local fingerprint version
	fingerprint=$(getprop ro.build.fingerprint)
	[ -n "$fingerprint" ] || fingerprint=$(getprop ro.vendor.build.fingerprint)
	[ -n "$fingerprint" ] || fingerprint="$(getprop ro.product.device)/$(uname -r)/$(file_hash "$T9015_KO")"
	version=$(sed -n 's/^versionCode=//p' "$MODDIR/module.prop")
	printf '%s|%s\n' "$fingerprint" "$version"
}

locked_out() {
	[ -f "$FAILED_BUILD" ] && [ "$(cat "$FAILED_BUILD")" = "$(build_key)" ]
}

uptime_seconds() {
	local seconds rest
	read -r seconds rest < "$PROC/uptime" || return 1
	seconds=${seconds%%.*}
	case "$seconds" in ''|*[!0-9]*) return 1 ;; esac
	echo "$seconds"
}

file_hash() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
helper_loaded() { grep -q '^t9015rate ' "$PROC/modules"; }
mounted() {
	local target
	target=$(readlink -f "$1") && [ -n "$target" ] &&
		grep -Fq " $target " "$PROC/1/mounts"
}

# Only grep's "no match" proves absence. A missing mount table is an error.
unmounted() {
	local target
	target=$(readlink -f "$1") && [ -n "$target" ] || return 1
	if grep -Fq " $target " "$PROC/1/mounts"; then return 1; else [ "$?" = 1 ]; fi
}

mount_matches() {
	mounted "$2" && "$BB" nsenter -t 1 -m -- "$BB" test "$1" -ef "$2"
}

# Recheck the entire set in init's mount namespace. A successful bind does
# not guarantee it is still visible after the other files have changed.
switch_complete() {
	mount_matches "$GEN_HAL" "$AUDIO_HAL" || return 1
	if [ "$1" = 1 ]; then
		mount_matches "$GEN_POLICY" "$POLICY" || return 1
	else
		unmounted "$POLICY" || return 1
	fi
	if [ "$2" = 1 ]; then
		mount_matches "$GEN_AML_CONFIG" "$AML_CONFIG" || return 1
	else
		unmounted "$AML_CONFIG" || return 1
	fi
	if [ "$3" = 1 ]; then dts_pair_ready; else dts_pair_absent; fi
}

module_enabled() {
	[ -d "$MODDIR" ] && [ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ]
}

module_running() {
	local policy config hd extra
	module_enabled && [ -d "$STATE" ] && [ ! -e "$PENDING" ] &&
		helper_loaded && [ -r "$STATE/active_layout" ] &&
		read -r policy config hd extra < "$STATE/active_layout" || return 1
	case "$policy:$config:$hd:$extra" in
	[01]:[01]:[01]:) switch_complete "$policy" "$config" "$hd" ;;
	*) return 1 ;;
	esac
}

# Keep module_running read-only for the ADB probe. Never replace an
# interrupted-boot or failed-apply diagnostic with a runtime warning.
check_running() {
	module_running && return 0
	if module_enabled && [ -d "$STATE" ] && [ ! -e "$PENDING" ] && ! locked_out; then
		set_status "Audio mount mismatch or helper unavailable. Disable the module and reboot. Log: $LOG"
	fi
	return 1
}

watcher_alive() {
	local boot pid extra
	[ -r "$STATE/watcher.pid" ] &&
		read -r boot pid extra < "$STATE/watcher.pid" || return 1
	case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
	[ -z "$extra" ] && [ "$boot" = "$(cat "$PROC/sys/kernel/random/boot_id")" ] &&
		kill -0 "$pid" 2>/dev/null &&
		tr '\000' '\n' < "$PROC/$pid/cmdline" | grep -Fxq -- '--watch'
}

listener_alive() {
	local producer reader extra
	watcher_alive && [ -r "$STATE/listener.pids" ] &&
		read -r producer reader extra < "$STATE/listener.pids" || return 1
	case "$producer:$reader" in :*|*:|*[!0-9:]*) return 1 ;; esac
	[ -z "$extra" ] && kill -0 "$producer" 2>/dev/null && kill -0 "$reader" 2>/dev/null
}

# DroidAudio service: call 21 = setDigitalAudioMode, call 22 = getDigitalAudioMode
# Modes: 0 PCM, 1 Auto, 2 Manual, 3 Passthrough, 4 Always
DROIDAUDIO=vendor.amlogic.hardware.droidaudio.IDroidAudio/default

read_codec_base() {
	local base
	base=$(cat "$SECTIONS/.data") || return 1
	case "$base" in
	0x[fF][fF][fF][fF][89a-fA-F]*[08]) ;;
	*) return 1 ;;
	esac
	case "${base#0x}" in *[!0-9a-fA-F]*) return 1 ;; esac
	[ "${#base}" -eq 18 ] && printf '%s\n' "$base"
}

t9015_data_base() (
	# Most devices allow root to read this directly. Keep any fallback
	# temporary, including on error or signal. Never log the address.
	read_codec_base && exit 0
	knob=$PROC/sys/kernel/kptr_restrict
	old=$(cat "$knob") || exit 1
	case "$old" in 1|2) ;; *) exit 1 ;; esac
	trap 'printf "%s\n" "$old" > "$knob" || exit 1' EXIT
	trap 'exit 1' HUP INT TERM
	if [ "$old" = 2 ]; then
		printf '1\n' > "$knob" && read_codec_base && exit 0
	fi
	printf '0\n' > "$knob" && read_codec_base
)

parse_mode() {
	# The first Parcel word is Binder status. Reject exceptions even if
	# the error payload contains what looks like a valid mode.
	tr '\t\r\n' '   ' | sed -n 's/^[^()]*Parcel( *\(0x00000000: *\)\{0,1\}00000000  *0000000\([0-4]\)[ )].*/\2/p'
}

digital_mode_get() {
	local mode
	mode=$("$BB" timeout 4 "$SYS/service" call "$DROIDAUDIO" 22 2>/dev/null | parse_mode)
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

overlay_set() {
	"$BB" timeout 5 "$SYS/cmd" overlay "$1" --user 0 "$OVERLAY_PKG" >/dev/null 2>&1
}

# A valid marker is the only evidence that Automatic is our temporary
# selection. Never infer that from the HAL mode or the original_mode snapshot.
refresh_pending() {
	local phase
	[ -f "$STATE/refresh.pending" ] || return 1
	phase=$(cat "$STATE/refresh.pending") || return 1
	case "$phase" in
	3|3:auto) return 0 ;;
	3:auto:*) case "${phase#3:auto:}" in ''|*[!0-9]*|0?*|???????????*) return 1 ;; esac ;;
	*) return 1 ;;
	esac
}

# An unmarked PCM/Auto/Manual/Always selection belongs to the user.
# Uninstall passes the pending flag captured before removing the state directory.
restore_mode() {
	local saved=$1 pending=${2:-0} mode
	case "$saved" in 0|1|2|3|4) ;; *) return 0 ;; esac
	mode=$(digital_mode_get) || return 1
	[ "$mode" != "$saved" ] || return 0
	if [ "$mode" = 3 ] || { [ "$pending" = 1 ] && [ "$mode" = 1 ]; }; then
		digital_mode_set "$saved"
	fi
}

hal_mode() {
	"$SYS/dumpsys" -t 4 media.audio_flinger 2>/dev/null |
		sed -n 's/.*digital_audio_mode[[:space:]]*:[[:space:]]*\([A-Z_][A-Z_]*\).*/\1/p' | head -n 1
}

# With arguments the caller is the supervisor. Check its PID observation
# again under the lock, including after syncing the marker to disk.
refresh_allowed() {
	check_running || return 1
	[ "$#" -gt 0 ] || return 0
	[ ! -e "$STATE/disable_hal_recovery" ] &&
		{ [ -z "$1" ] || [ "$(service_pid vendor.audio-hal)" = "$1" ]; }
}

# Return 2 for a skipped attempt, 1 for unconfirmed BYPASS and 3 only
# when an actual Passthrough write is still outstanding. A timestamped
# 3:auto marker protects a delayed request without claiming Auto forever.
recover_bypass() (
	local mode fresh=0 restored=0 phase now since
	mkdir "$STATE/refresh.lock" 2>/dev/null || exit 2
	trap 'rmdir "$STATE/refresh.lock" 2>/dev/null || :' EXIT
	trap 'exit 1' HUP INT TERM
	refresh_allowed "$@" || exit 2
	if ! refresh_pending; then
		[ -z "${2:-}" ] || exit 2
		[ "$(hal_mode)" = AUTO ] && [ "$(digital_mode_get)" = 3 ] || exit 2
		now=$(uptime_seconds) || exit 2
		write_marker "$STATE/refresh.pending" "3:auto:$now" || exit 2
		if ! sync || [ "$(hal_mode)" != AUTO ] || [ "$(digital_mode_get)" != 3 ] ||
		   ! refresh_allowed "$@"; then
			rm -f "$STATE/refresh.pending"
			exit 2
		fi
		log "HAL in AUTO with Passthrough selected, refreshing output mode"
		fresh=1
		if request_mode 1; then
			:
		elif [ "$?" = 1 ]; then
			# A definite refusal owns no future Automatic selection, even
			# if the very next read loses Binder. Timeouts stay pending.
			rm -f "$STATE/refresh.pending"
			exit 1
		fi
		if [ "$(digital_mode_get)" = 1 ]; then
			write_marker "$STATE/refresh.pending" 3 || exit 1
		else
			log "Automatic mode not acknowledged during refresh"
			sleep 1
		fi
	fi
	mode=$(digital_mode_get) || exit 1
	phase=$(cat "$STATE/refresh.pending") || exit 1
	# Only an unobserved Automatic request expires. A confirmed temporary
	# selection (phase 3) remains recoverable through long Binder outages.
	case "$phase" in
	3:auto:*)
		now=$(uptime_seconds) || exit 1
		since=${phase#3:auto:}
		if [ "$now" -lt "$since" ] || [ $((now-since)) -ge 90 ]; then
			rm -f "$STATE/refresh.pending" || exit 1
			log "Automatic never observed in time, ending refresh wait"
			[ "$mode" = 3 ] && [ "$(hal_mode)" = BYPASS ]
			exit $?
		fi ;;
	esac
	case "$mode" in
	1)
		[ "${2:-}" != observe ] || exit 2
		write_marker "$STATE/refresh.pending" 3 || exit 1
		restored=1 ;;
	3)
		if [ "$phase" != 3 ]; then
			if [ "$phase" = 3:auto ]; then
				now=$(uptime_seconds) || exit 1
				write_marker "$STATE/refresh.pending" "3:auto:$now" || exit 1
			fi
			if [ "$fresh" = 0 ] && [ "$#" = 0 ] && [ "$(hal_mode)" != BYPASS ]; then
				refresh_allowed "$@" || exit 2
				digital_mode_set 3 || log "Manual Passthrough request unconfirmed"
			fi
			exit 1
		fi ;;
	0|2|4) rm -f "$STATE/refresh.pending"; exit 1 ;;
	esac
	if [ "$restored" = 1 ]; then
		refresh_allowed "$@" || exit 2
		digital_mode_set 3 || log "Passthrough restore not acknowledged"
	fi
	# Confirm after settling. Preserve the journal on a lost Binder reply,
	# including after an apparently successful immediate readback.
	sleep 1
	case "$(digital_mode_get)" in
	3)
		rm -f "$STATE/refresh.pending" || exit 1 ;;
	0|2|4) rm -f "$STATE/refresh.pending"; exit 1 ;;
	*) [ "$restored" = 0 ] || exit 3; exit 1 ;;
	esac
	[ "$(hal_mode)" = BYPASS ]
)

update_output_status() {
	local mode actual=""
	if refresh_pending; then
		set_output_status "" ""
	elif mode=$(digital_mode_get); then
		if [ "$mode" = 3 ]; then actual=$(hal_mode); fi
		set_output_status "$mode" "$actual"
	fi
}

audio_ready() {
	[ "$(getprop init.svc.vendor.audio-hal)" = running ] &&
		[ "$(getprop init.svc.audioserver)" = running ] &&
		"$BB" timeout 4 "$SYS/service" check media.audio_flinger 2>/dev/null | grep -q ': found'
}

droidaudio_running() {
	[ "$(getprop init.svc.droidaudio)" = running ]
}

service_pid() {
	local pid
	pid=$(getprop "init.svc_debug_pid.$1")
	case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
	printf '%s\n' "$pid"
}

mode_name() {
	case "$1" in
	0) echo PCM ;; 1) echo Automatic ;; 2) echo Manual ;;
	3) echo Passthrough ;; 4) echo Always ;; *) echo unknown ;;
	esac
}

surround_has_truehd() {
	"$BB" awk '/<surroundSound>/ { s = 1 } s && /AUDIO_FORMAT_DOLBY_TRUEHD/ { f = 1 }
	     /<\/surroundSound>/ { s = 0 } END { exit !f }' "$1"
}

surround_has_dtshd() {
	"$BB" awk '/<surroundSound>/ { s = 1 } s && /AUDIO_FORMAT_DTS_HD/ { f = 1 }
	     /<\/surroundSound>/ { s = 0 } END { exit !f }' "$1"
}

settings_overlay_compatible() {
	[ "$(sha256sum "$TVSETTINGS_APK" 2>/dev/null | cut -d' ' -f1)" = "$TVSETTINGS_SHA256" ]
}

# Prints ca or us for a known audio HAL build (stock or already patched), nothing otherwise.
hal_variant() {
	case "$(sha256sum "$AUDIO_HAL" 2>/dev/null | cut -d' ' -f1)" in
	"$HAL_STOCK_CA" | "$HAL_PATCHED_CA" | "$HAL_OLD_CA") echo ca ;;
	"$HAL_STOCK_US" | "$HAL_PATCHED_US" | "$HAL_OLD_US") echo us ;;
	esac
}

compat_check() {
	local device kernel ko_sum line
	device=$(getprop ro.product.device)
	kernel=$(uname -r)

	[ -f "$T9015_KO" ] || { COMPAT_REASON="T9015 codec driver not found"; return 1; }
	ko_sum=$(sha256sum "$T9015_KO" | cut -d' ' -f1)

	for line in $SUPPORTED_BUILDS; do
		if [ "$line" = "$device|$kernel|$ko_sum" ]; then
			[ -f "$AUDIO_HAL" ] || { COMPAT_REASON="audio HAL not found"; return 1; }
			[ -n "$(hal_variant)" ] || { COMPAT_REASON="audio HAL is not a build this module has patched"; return 1; }
			"$BB" tr '\000' '\n' < "$AUDIO_HAL" | "$BB" grep -Fq "$TRUEHD_PROP" || {
				COMPAT_REASON="audio HAL has no TrueHD passthrough switch"
				return 1
			}
			grep -q '<surroundSound>' "$POLICY" 2>/dev/null || {
				COMPAT_REASON="audio policy has no surround format list"
				return 1
			}
			if ! grep -q Passthrough_Audio_Config "$AML_CONFIG" &&
			   [ "$(sha256sum "$AML_CONFIG" | cut -d' ' -f1)" != "$AML_CONFIG_STOCK_SHA256" ]; then
				COMPAT_REASON="audio HAL config is not the stock file"
				return 1
			fi
			return 0
		fi
	done
	COMPAT_REASON="unsupported build (device=$device kernel=$kernel)"
	return 1
}

compat_runtime() {
	COMPAT_REASON=""
	[ -r "$SECTIONS/.data" ] || {
		COMPAT_REASON="T9015 codec driver is not loaded"
		return 1
	}
	grep -q AMLAUGESOUND "$PROC/asound/cards" 2>/dev/null || {
		COMPAT_REASON="Amlogic sound card is not registered"
		return 1
	}
	droidaudio_running || {
		COMPAT_REASON="init.svc.droidaudio is not visible and running"
		return 1
	}
	[ -n "$(digital_mode_get)" ] || {
		COMPAT_REASON="vendor audio service is not answering"
		return 1
	}
	return 0
}
