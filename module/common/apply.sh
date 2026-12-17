# Does the actual work. service.sh sources this once the box has finished
# booting, so nothing in here can get in the way of Android starting up.
#
# Roughly:
#   1. load t9015rate.ko so the HDMI audio link can run at 192 kHz
#   2. mount the patched audio HAL with DTS-HD support
#   3. mount a copy of the audio policy with TrueHD and DTS_HD added
#   4. mount a copy of aml_audio_config.json with hidden options turned on
#   5. flip the TrueHD prop on and the "always DD+" prop off
#   5b. DTS-HD MA over HDMI HBR: patched libamladecs.so + replacement DTS decoder (common/dtshd.sh)
#   6. restart audio so it all takes effect
#   7. set the HAL to real Passthrough (BYPASS) mode so TrueHD/DTS-HD bitstreams go through raw
#   8. turn on the "Audio output mode" row in Settings
#
# The user's surround sound setting (Auto / Manual / None) in the standard
# Android settings controls which formats are advertised to apps. The HAL's
# internal Passthrough mode is set silently — it only affects whether the HAL
# sends bitstreams raw or re-encodes them. With Passthrough set, Auto mode
# works as expected: formats the amp supports get detected and passed through.
#
# If anything goes wrong partway, everything done so far is put back.

STATE=/data/adb/onn_lossless
LOG=$STATE/apply.log
PENDING=$STATE/apply.pending
GEN_POLICY=$STATE/audio_policy_configuration.xml
GEN_AML_CONFIG=$STATE/aml_audio_config.json
HELPER=$MODDIR/kernel/t9015rate.ko
. "$MODDIR/common/dtshd.sh"

mkdir -p "$STATE"
[ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ] && {
	tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
}

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

set_status() {
	local text
	text=$(printf '%s' "$1" | sed 's/[&|\\]/\\&/g')
	sed -i "s|^description=.*|description=$text|" "$MODDIR/module.prop"
	log "status: $1"
}

audio_restart() {
	/system/bin/stop vendor.audio-hal
	/system/bin/stop audioserver
	/system/bin/start vendor.audio-hal
	/system/bin/start audioserver
	local i=0
	while [ $i -lt 30 ]; do
		if [ "$(getprop init.svc.vendor.audio-hal)" = running ] &&
		   [ "$(getprop init.svc.audioserver)" = running ] &&
		   /system/bin/service check media.audio_flinger | grep -q ': found'; then
			sleep 3
			[ "$(getprop init.svc.audioserver)" = running ] && return 0
		fi
		sleep 1
		i=$((i + 1))
	done
	return 1
}

droidaudio_restart() {
	/system/bin/stop droidaudio
	/system/bin/start droidaudio
	local i=0
	while [ $i -lt 20 ]; do
		[ -n "$(digital_mode_get)" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}

mounted() { grep -q " $(readlink -f "$1") " /proc/1/mounts; }
bind() { $BB nsenter -t 1 -m -- /system/bin/mount --bind "$1" "$2"; }
unbind() { mounted "$1" && $BB nsenter -t 1 -m -- /system/bin/umount "$1"; }

overlay_set() { /system/bin/cmd overlay "$1" --user 0 "$OVERLAY_PKG" >/dev/null 2>&1; }

rollback() {
	log "rolling back"
	unbind "$DTS_LIB"
	unbind "$AMLADECS"
	unbind "$AML_CONFIG"
	unbind "$POLICY"
	unbind "$AUDIO_HAL"
	resetprop --delete "$TRUEHD_PROP" 2>/dev/null
	[ -n "$OLD_FORCEDDP" ] && resetprop "$FORCEDDP_PROP" "$OLD_FORCEDDP"
	grep -q '^t9015rate ' /proc/modules && /system/bin/rmmod t9015rate
	audio_restart || log "audio services did not restart after rollback"
	droidaudio_restart || log "vendor audio service did not restart after rollback"
	overlay_set disable
}

fail() {
	log "FAILED: $1"
	[ "$2" = rollback ] && rollback
	rm -f "$PENDING"
	set_status "Inactive: $1. Nothing is changed. Log: $LOG"
	exit 0
}

# Inject DTS_HD into the audio policy:
#   1. Add DTS_HD profile to "compress offload" mixPort (DIRECT+COMPRESS_OFFLOAD,
#      no HW_AV_SYNC — avoids the audioserver crash from tunnel outputs)
#   2. Add DTS_HD profile to "ms12 direct" mixPort (DIRECT only)
#   3. Add DOLBY_TRUEHD and DTS_HD to the <surroundSound> format list
#   4. Add DTS and DTS_HD profiles to the HDMI Out device port so
#      AudioDeviceInfo.getEncodings() exposes them to apps
#   5. Add a static 7.1 DTS profile to the same two mixPorts. The HAL's dynamic DTS profile stops
#      at 5.1, and ExoPlayer (Media3) maps MKV "A_DTS" tracks to plain DTS and checks the channel
#      count against the mixPort profiles (getDirectProfilesForAttributes), so 7.1 DTS-HD MA / DTS:X
#      was refused passthrough and decoded to PCM (Nuvio, Ex Machina DTS:X 7.1).
DTS_HD_PROFILE='<profile name="dtshd raw" format="AUDIO_FORMAT_DTS_HD" samplingRates="44100 48000 88200 96000 192000" channelMasks="AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1" />'
DTS_PROFILE='<profile name="dts raw" format="AUDIO_FORMAT_DTS" samplingRates="32000 44100 48000" channelMasks="AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1" />'
make_policy() {
	awk -v dtshd_profile="$DTS_HD_PROFILE" -v dts_profile="$DTS_PROFILE" '
		# Insert DTS_HD and 7.1 DTS profiles into compress offload and ms12 direct mixPorts
		/name="compress offload"/ || /name="ms12 direct"/ { in_mix = 1; has_dtshd_mix = 0; has_dts_mix = 0 }
		in_mix && /AUDIO_FORMAT_DTS_HD/ { has_dtshd_mix = 1 }
		in_mix && /"AUDIO_FORMAT_DTS"/ { has_dts_mix = 1 }
		in_mix && /<\/mixPort>/ {
			match($0, /^[ \t]*/)
			indent = substr($0, 1, RLENGTH) "    "
			if (!has_dtshd_mix) print indent dtshd_profile
			if (!has_dts_mix)   print indent dts_profile
			in_mix = 0
		}
		# Expand bare HDMI Out device port to include DTS and DTS_HD profiles
		/tagName="HDMI Out".*role="sink"/ && /\/>/ {
			match($0, /^[ \t]*/)
			indent = substr($0, 1, RLENGTH)
			sub(/\/>/, ">", $0)
			print
			print indent "    <profile name=\"\" format=\"AUDIO_FORMAT_DTS\" samplingRates=\"32000 44100 48000\" channelMasks=\"AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1\" />"
			print indent "    <profile name=\"\" format=\"AUDIO_FORMAT_DTS_HD\" samplingRates=\"44100 48000 88200 96000 192000\" channelMasks=\"AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1\" />"
			print indent "</devicePort>"
			next
		}
		# Insert DTS_HD into surroundSound format list
		/<surroundSound>/ { in_ss = 1 }
		in_ss && /<\/formats>/ && !ss_done {
			match($0, /^[ \t]*/)
			indent = substr($0, 1, RLENGTH) "    "
			if (!has_truehd) print indent "<format name=\"AUDIO_FORMAT_DOLBY_TRUEHD\" />"
			if (!has_dtshd)  print indent "<format name=\"AUDIO_FORMAT_DTS_HD\" />"
			ss_done = 1
		}
		in_ss && /AUDIO_FORMAT_DOLBY_TRUEHD/ { has_truehd = 1 }
		in_ss && /AUDIO_FORMAT_DTS_HD/ { has_dtshd = 1 }
		{ print }
		/<\/surroundSound>/ { in_ss = 0 }
	' "$POLICY" > "$GEN_POLICY" || return 1
	surround_has_truehd "$GEN_POLICY" || return 1
	surround_has_dtshd "$GEN_POLICY" || return 1
	grep -q 'AUDIO_FORMAT_DTS_HD.*compress offload\|compress offload.*AUDIO_FORMAT_DTS_HD' "$GEN_POLICY" 2>/dev/null || \
		grep -q 'dtshd raw' "$GEN_POLICY" || return 1
	tail -n 3 "$GEN_POLICY" | grep -q '</audioPolicyConfiguration>' || return 1
	chmod 0644 "$GEN_POLICY"
	chcon u:object_r:vendor_configs_file:s0 "$GEN_POLICY"
}

make_aml_config() {
	cat > "$GEN_AML_CONFIG" <<-'EOF'
	{
	    "HDMITX_Src_Select": 4,
	    "HDMITX_Multi_CH_Src_Select": 3,
	    "HDMITX_HBR_Src_Select": 3,
	    "Passthrough_Audio_Config": 1,
	    "Dolby_DRC_Audio_Config": 1,
	    "Dts_DRC_Audio_Config": 1
	}
	EOF
	chmod 0644 "$GEN_AML_CONFIG"
	chcon u:object_r:vendor_configs_file:s0 "$GEN_AML_CONFIG"
}

log "---- boot $(getprop ro.boot.bootreason) uptime $(cut -d' ' -f1 /proc/uptime)s"

if [ -f "$PENDING" ]; then
	rm -f "$PENDING"
	overlay_set disable
	touch "$MODDIR/disable"
	set_status "Disabled itself: the box rebooted while passthrough was being applied. Re-enable in Magisk to try again. Log: $LOG"
	exit 0
fi

if ! compat_check || ! compat_runtime; then
	overlay_set disable
	fail "$COMPAT_REASON"
fi
command -v resetprop >/dev/null || fail "resetprop not found"

touch "$PENDING"
sync

# 1. Kernel helper for 192 kHz HDMI audio (needed for TrueHD)
if ! grep -q '^t9015rate ' /proc/modules; then
	base=$(t9015_data_base)
	case "$base" in
	0x0000000000000000 | 0x0 | "") fail "could not read the codec driver's address" ;;
	esac
	if ! /system/bin/insmod "$HELPER" data_base="$base" 2>> "$LOG"; then
		dmesg | grep t9015rate | tail -n 3 >> "$LOG"
		fail "kernel helper refused to load"
	fi
	log "kernel helper loaded (data_base=$base)"
fi

# 2. Patched HAL with DTS-HD support
case "$(hal_variant)" in
ca) PATCHED_HAL="$MODDIR/hal/audio.primary.amlogic.patched.so" ;;
us) PATCHED_HAL="$MODDIR/hal/audio.primary.amlogic.patched.us.so" ;;
*) fail "audio HAL is not a build this module has patched" ;;
esac
if [ ! -f "$PATCHED_HAL" ]; then
	fail "patched HAL binary not found"
fi
log "HAL variant: $(hal_variant)"
cp "$PATCHED_HAL" "$STATE/audio.primary.amlogic.so"
chmod 0644 "$STATE/audio.primary.amlogic.so"
chcon u:object_r:vendor_file:s0 "$STATE/audio.primary.amlogic.so"
bind "$STATE/audio.primary.amlogic.so" "$AUDIO_HAL" || fail "could not mount the patched HAL" rollback
log "patched HAL mounted"

# 3. Audio policy with TrueHD and DTS_HD in surround formats
if ! surround_has_truehd "$POLICY" || ! surround_has_dtshd "$POLICY"; then
	make_policy || fail "could not build the edited audio policy" rollback
	bind "$GEN_POLICY" "$POLICY" || fail "could not mount the edited audio policy" rollback
	log "audio policy mounted"
fi

# 4. HAL config with hidden options enabled
if ! grep -q Passthrough_Audio_Config "$AML_CONFIG"; then
	make_aml_config || fail "could not write the audio HAL config" rollback
	bind "$GEN_AML_CONFIG" "$AML_CONFIG" || fail "could not mount the audio HAL config" rollback
	log "audio HAL config mounted"
fi

# 5. Props for TrueHD (memory only, gone on reboot)
OLD_FORCEDDP=$(getprop "$FORCEDDP_PROP")
resetprop "$TRUEHD_PROP" true
resetprop "$FORCEDDP_PROP" false
log "props set ($FORCEDDP_PROP was '$OLD_FORCEDDP')"

# 5b. DTS-HD MA lossless (HBR). Non-fatal: if the wrapper is not the expected build this is
#     skipped and DTS Core passthrough keeps working with the stock libraries.
apply_dtshd || log "DTS-HD MA lossless not enabled (see above); DTS Core only"

# 6. Restart audio services so they pick up the new HAL and policy
audio_restart || fail "audio services did not come back" rollback
droidaudio_restart || fail "vendor audio service did not come back" rollback
log "audio services restarted"

# 7. Put the HAL in real Passthrough mode (DroidAudio 3 -> HAL BYPASS=6). The MS12 TrueHD bypass and
#    DTS-HD paths all key off BYPASS; in Auto the HAL decodes TrueHD to PCM in MS12 and re-wraps it as
#    MAT 2.0 (PCM). Verified on the Canadian box: TrueHD and DTS-HD MA both bitstream correctly in
#    Passthrough with the patched HAL (patches 1+2 only).
mode=$(digital_mode_get)
digital_mode_set 3 || log "WARN: could not set DroidAudio to Passthrough"
log "DroidAudio mode set (was: $(mode_name "$mode"), now: $(mode_name "$(digital_mode_get)"))"
log "HAL reports: $(hal_mode)"

rm -f "$PENDING"

# 8. Settings row
if settings_overlay_compatible && overlay_set enable; then
	log "Settings row enabled"
fi

if [ "$DTSHD_MOUNTED" = 1 ]; then
	set_status "Active. TrueHD/Atmos + DTS-HD MA lossless passthrough enabled. Use surround sound settings (Auto/Manual) as normal. Log: $LOG"
else
	set_status "Active. TrueHD/Atmos lossless + DTS Core passthrough (DTS-HD MA not available on this build). Log: $LOG"
fi
