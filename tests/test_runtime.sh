#!/bin/sh
# Runs with BusyBox ash, mksh or dash on Linux. No root, ADB or live mounts.
set -eu
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
real_bb=$(command -v busybox)
export SIM="$root"
MODDIR=$root/module
mkdir -p "$MODDIR" "$root/bin" "$root/state" "$root/proc/1" "$root/proc/42" "$root/proc/sys/kernel"
cp -R module/common module/hal module/kernel module/module.prop module/action.sh "$MODDIR/"
. "$MODDIR/common/compat.sh"
SYS=$root/bin
PROC=$root/proc
STATE=$root/state
LOG=$STATE/apply.log
PENDING=$STATE/apply.pending
ORIGINAL_MODE=$STATE/original_mode
FAILED_BUILD=$STATE/failed_fingerprint
SECTIONS=$root
. "$MODDIR/common/apply.sh"
. "$MODDIR/common/home.sh"
. "$MODDIR/common/watch.sh"
AUDIO_HAL=$root/hal
POLICY=$root/policy
AML_CONFIG=$root/config
AMLADECS=$root/wrapper
DTS_LIB=$root/decoder

die() { echo "FAILED: $*" >&2; cat "$LOG" >&2 || :; exit 1; }
eq() { [ "$1" = "$2" ] || die "expected '$2', got '$1'"; }
# shellcheck disable=SC2329 # used by the sourced module
sleep() { :; }
sync() { :; }
chcon() { [ ! -e "$root/label_error" ]; }
# Simulate only namespace entry. All parsing, byte patching and verification
# use the real BusyBox applets.
test_bb() {
	if [ "$1" = nsenter ]; then
		shift 5
		case "$1" in
		"$SYS/mount")
			if [ -f "$root/early_hal" ] && [ "$4" = "$(cat "$root/early_hal")" ]; then
				echo running > "$root/vendor.audio-hal"
				touch "$root/started_early"
			fi
			[ ! -f "$root/mount_error" ] || [ "$4" != "$DTS_LIB" ] || return 1
			if [ -e "$root/foreign_race" ] && [ "$4" = "$AMLADECS" ]; then
				echo "foreign $4 rw" >> "$PROC/1/mounts"
				return 1
			fi
			echo "dev $4 rw $3" >> "$PROC/1/mounts"
			if [ "$4" = "$DTS_LIB" ] && [ -f "$root/displaced" ]; then
				sed -i "\|^dev $AMLADECS rw|d" "$PROC/1/mounts"
				if [ "$(cat "$root/displaced")" = replaced ]; then
					echo "foreign $AMLADECS rw" >> "$PROC/1/mounts"
				fi
			fi
			if [ -e "$root/late_conflict" ] && [ "$4" = "$AMLADECS" ]; then
				echo "foreign $DTS_LIB rw" >> "$PROC/1/mounts"
			fi
			if [ -f "$root/interrupt_mount" ] && [ "$4" = "$(cat "$root/interrupt_mount")" ]; then
				"$SYS/interrupt"
			fi ;;
		"$BB")
			[ "$2" = test ] && [ "$4" = -ef ] || die "unexpected mount check"
			grep -Fxq "dev $5 rw $3" "$PROC/1/mounts" ;;
		"$SYS/umount")
			echo "$2" >> "$root/unmounted"
			[ ! -f "$root/umount_error" ] || [ "$2" != "$AMLADECS" ] || return 1
			sed -i "\|^dev $2 rw|d" "$PROC/1/mounts" ;;
		*) die "unexpected namespace operation" ;;
		esac
	else
		"$real_bb" "$@"
	fi
}
BB=test_bb

# Signal only the shell running this private fixture, just before a simulated
# system command returns. The trap runs before the next shell assignment.
cat > "$SYS/interrupt" <<'EOF'
#!/bin/sh
[ -n "$SIM" ] && [ "$0" = "$SIM/bin/interrupt" ] || exit 2
tr '\000' ' ' < "/proc/$PPID/cmdline" | grep -Fq 'test_runtime.sh' || exit 2
kill -TERM "$PPID"
EOF
chmod +x "$SYS/interrupt"

cat > "$SYS/sim" <<'EOF'
#!/bin/sh
cd "$SIM"
case "${0##*/}" in
insmod)
	touch loaded
	echo "t9015rate 0" > proc/modules
	if [ -e interrupt_helper ]; then exec "$SIM/bin/interrupt"; fi ;;
rmmod) : > proc/modules; touch unloaded ;;
stop)
	echo "$1" >> stops
	if [ -e stuck ] || [ -e "stuck-$1" ]; then echo "$1" >> refused; exit 1; fi
	echo stopped > "$1" ;;
start)
	echo "$1" >> starts
	if [ -f "fail-first-$1" ]; then rm "fail-first-$1"; exit 1; fi
	if [ "$(cat "$1")" = running ]; then touch redundant; exit 0; fi
	echo running > "$1"
	if [ "$1" = vendor.audio-hal ] && [ -e applied_pid ] && [ ! -e reuse_pid ]; then
		echo "$(( $(cat applied_pid) + 1 ))" > applied_pid
	fi
	if [ "$1" = vendor.audio-hal ] && [ -e hal_reset ]; then echo 1 > mode; echo AUTO > halmode; fi
	if [ "$1" = droidaudio ] && [ -e reset_mode ]; then echo 1 > mode; fi ;;
service)
	case "$1" in
	check)
		if [ -e needs_droid ] && [ "$(cat droidaudio)" != running ]; then exit 1; fi
		if [ -f slow_checks ] && [ -s stops ]; then
			left=$(cat slow_checks)
			if [ "$left" -gt 0 ]; then echo "$((left-1))" > slow_checks; exit 1; fi
		fi
		echo 'Service media.audio_flinger: found' ;;
	call)
		if [ "$3" = 22 ]; then
			[ ! -e binder_down ] || exit 1
			if [ -e return_during_read ]; then
				echo read >> reads
				if [ "$(wc -l < reads)" = 2 ]; then
					echo "topResumedActivity=ActivityRecord{ab12 u0 $(cat return_during_read)/.Player t2}" > tasks
				fi
			fi
			if [ -f stale_reads ]; then
				left=$(cat stale_reads)
				if [ "$left" -gt 0 ]; then
					echo "$((left-1))" > stale_reads
				else
					mv queued_mode mode
					rm stale_reads
					if [ "$(cat mode)" = 3 ]; then echo BYPASS > halmode; fi
				fi
			fi
			printf 'Result: Parcel(\n  0x00000000:\t00000000 0000000%s )\n' "$(cat mode)"
		else
			echo "$5" >> modes
			if [ -e "reject-$5" ]; then
				if [ -e lose_reads ]; then touch binder_down; fi
				echo 'Result: Parcel(ffffffff 00000000 )'
				exit 0
			fi
			if [ "$5" = 1 ] && [ -e refuse_auto ]; then rm refuse_auto; exit 1; fi
			if [ "$5" = 1 ] && [ -e reject_parcel ]; then
				echo 'Result: Parcel(ffffffff 00000000 )'
				exit 0
			fi
			if [ -e "delay-$5" ]; then
				echo "$5" > queued_mode
				cp "delay-$5" stale_reads
				exit 0
			fi
			if [ "$5" = 3 ] && [ -e refuse_mode ]; then exit 1; fi
			if [ "$5" = 1 ] && [ -e delay_auto ]; then echo 1 > queued; exit 0; fi
			echo "$5" > mode
			if [ "$5" = 1 ] && [ -e interrupt_refresh ]; then
				# Simulate the service accepting Automatic then disappearing.
				grep -Eq '^3(:auto(:[0-9]+)?)?$' state/refresh.pending && touch journal_before_auto
				touch binder_down
			fi
			if [ "$5" = 3 ] && [ -e accept_bypass ]; then echo BYPASS > halmode; fi
			if [ "$5" = 3 ] && [ -e concurrent_mode ]; then cat concurrent_mode > mode; fi
		fi ;;
	esac ;;
cmd) if [ "$1" = package ]; then echo 'tv.launcher/.Home'; else echo "$*" >> overlays; fi ;;
dumpsys)
	case "$3" in
	activity) cat tasks ;;
	media.audio_flinger)
		if [ -e race ]; then
			echo sample >> samples
			if [ "$(wc -l < samples)" = 3 ]; then
				if [ "$(cat race)" = pcm ]; then echo 0 > mode; else : > proc/modules; fi
			fi
		fi
		cat audio; echo "digital_audio_mode : $(cat halmode)" ;;
	esac ;;
logcat) cat events ;;
app_process)
	[ -f "$CLASSPATH" ] || exit 2
	[ "$3" = --handoff ] || exit 2
	read -r pid session pkg retry || exit 3
	[ -n "$pid" ] && [ -n "$session" ] && [ -n "$pkg" ] || exit 3
	echo "$1 $2 $pid $session $pkg${retry:+ $retry}" >> requests
	if [ -e proxy_error ]; then exit 2; fi
	if [ -e after_seek ] && [ -z "$retry" ]; then
		cp after_seek audio
		echo "seek $pid $session 91234"
	else
		if [ -e after_pcm ]; then cp after_pcm audio; fi
		echo pcm
	fi ;;
*) exit 2 ;;
esac
EOF
chmod +x "$SYS/sim"
for tool in insmod rmmod start stop service cmd logcat app_process dumpsys; do
	ln -s sim "$SYS/$tool"
done

firmware=release1
hal_pid=123
getprop() {
	case "$1" in
	ro.build.fingerprint) echo "$firmware" ;;
	init.svc.droidaudio) if [ ! -f "$root/hidden_droidaudio" ]; then cat "$root/droidaudio"; fi ;;
	init.svc_debug_pid.vendor.audio-hal)
		if [ -e "$root/applied_pid" ]; then cat "$root/applied_pid"; else echo "$hal_pid"; fi ;;
	init.svc_debug_pid.*) echo "$hal_pid" ;;
	init.svc.*) cat "$root/${1#init.svc.}" ;;
	"$TRUEHD_PROP"|"$FORCEDDP_PROP") if [ -f "$root/$1" ]; then cat "$root/$1"; fi ;;
	esac
}
resetprop() {
	if [ "$1" = --delete ]; then rm -f "$root/$2"; else echo "$2" > "$root/$1"; fi
}

eq "$(printf 'Result: Parcel(00000000 00000003 pdf)' | parse_mode)" 3
eq "$(printf 'Result: Parcel(00000001 00000000 00000003 )' | parse_mode)" ""
eq "$(printf 'Result: Parcel(00000000 00000007 )' | parse_mode)" ""
eq "$(printf 'Result: Parcel(00000000 00000000)' | parse_mode)" 0
eq "$(printf 'Result: Parcel(00000000 00000003f )' | parse_mode)" ""
echo 2 > "$PROC/sys/kernel/kptr_restrict"
echo 0x0000000000000000 > "$SECTIONS/.data"
if t9015_data_base; then die "accepted masked pointer"; fi
eq "$(cat "$PROC/sys/kernel/kptr_restrict")" 2
echo 0xffffffc012345678 > "$SECTIONS/.data"
eq "$(t9015_data_base)" 0xffffffc012345678

cat > "$POLICY" <<'EOF'
<audioPolicyConfiguration>
  <mixPort name="compress offload"
     role="source" flags="AUDIO_OUTPUT_FLAG_DIRECT">
    <!-- <profile format="AUDIO_FORMAT_DTS_HD" /> -->
  </mixPort>
  <mixPort name="ms12 direct" role="source">
    <profile name="existing" format="AUDIO_FORMAT_DTS_HD" />
  </mixPort>
  <mixPort name="tunnel" flags="AUDIO_OUTPUT_FLAG_HW_AV_SYNC">
  </mixPort>
  <mixPort name="tunnel compress offload" flags="AUDIO_OUTPUT_FLAG_HW_AV_SYNC" maxOpenCount="1">
  </mixPort>
  <mixPort name="direct pcm" role="source" maxOpenCount="3" maxActiveCount="3">
  </mixPort>
  <devicePort tagName="HDMI Out" role="sink" />
  <surroundSound>
    <formats>
      <format name="AUDIO_FORMAT_DOLBY_TRUEHD" />
      <format name="AUDIO_FORMAT_DTS_HD" />
    </formats>
  </surroundSound>
</audioPolicyConfiguration>
EOF
if policy_complete "$POLICY"; then die "surround list is insufficient"; fi
make_policy || die "policy generation"
eq "$(grep -c 'dtshd raw' "$GEN_POLICY")" 1
eq "$(grep -c 'format="AUDIO_FORMAT_DTS"' "$GEN_POLICY")" 3
dts_profile='<profile name="dts raw" format="AUDIO_FORMAT_DTS" samplingRates="32000 44100 48000" channelMasks="AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1" />'
for port in "compress offload" "ms12 direct"; do
	range="/name=\"$port\"/,/<\/mixPort>/"
	grep "name=\"$port\"" "$GEN_POLICY" | grep -q 'maxOpenCount="2" maxActiveCount="1"' || die "missing second slot on $port"
	for stale in 's/ maxOpenCount="2"//' 's/maxActiveCount="1"/maxActiveCount="2"/' 's/maxOpenCount="2"/maxOpenCount="1"/'; do
		sed "$range { $stale; }" "$GEN_POLICY" > "$root/single"
		if policy_complete "$root/single"; then die "accepted wrong output limits on $port"; fi
		"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/single" > "$root/repaired"
		policy_complete "$root/repaired" || die "could not fix output limits on $port"
	done
	sed -n "$range p" "$GEN_POLICY" | grep -Fq "$dts_profile" || die "missing 7.1 DTS on $port"
	sed "$range { /name=\"dts raw\"/d; }" "$GEN_POLICY" > "$root/missing-dts"
	if policy_complete "$root/missing-dts"; then die "accepted missing DTS on $port"; fi
	"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/missing-dts" > "$root/repaired"
	cmp "$GEN_POLICY" "$root/repaired" || die "failed to repair just $port"
done
grep -q 'name="tunnel compress offload".* maxOpenCount="1">' "$GEN_POLICY" || die "tunneled output changed"
grep -q 'name="direct pcm".* maxOpenCount="3" maxActiveCount="3">' "$GEN_POLICY" || die "PCM changed"
for malformed in 'maxOpenCount="c"' 'maxOpenCount="2" maxOpenCount="1"'; do
	sed "s/maxOpenCount=\"2\"/$malformed/" "$GEN_POLICY" > "$root/bad-limit"
	if "$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/bad-limit" >/dev/null; then die "invalid port limit"; fi
done
echo "Paired passthrough slots, active limit and unchanged tunnel/PCM ports passed"
# The 7.1 mask must belong to plain DTS, even if DTS-HD supports it too.
sed '/name="dts raw"/s/ AUDIO_CHANNEL_OUT_7POINT1//' "$GEN_POLICY" > "$root/dts51"
if policy_complete "$root/dts51"; then die "accepted 5.1-only DTS"; fi
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/dts51" > "$root/repaired"
policy_complete "$root/repaired" || die "failed to supply 7.1 alongside 5.1"
# Keep existing vendor profiles, including wrapped attributes and different names.
sed 's/name="dts raw" /name="vendor" /; /name="vendor"/s/ channelMasks=/\
        channelMasks=/' "$GEN_POLICY" > "$root/wrapped"
policy_complete "$root/wrapped" || die "missed existing 7.1 DTS"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/wrapped" > "$root/twice"
cmp "$root/wrapped" "$root/twice" || die "changed existing 7.1 DTS"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$GEN_POLICY" > "$root/twice"
cmp "$GEN_POLICY" "$root/twice" || die "policy not idempotent"
sed '/format="AUDIO_FORMAT_DTS_HD" samplingRates/s/format="AUDIO_FORMAT_DTS_HD"/format="AUDIO_FORMAT_AC3"/' "$GEN_POLICY" > "$root/open"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/open" > "$root/filled"
policy_complete "$root/filled" || die "existing HDMI port"
sed '/ms12 direct/d' "$POLICY" > "$root/bad"
if "$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/bad" >/dev/null; then die "accepted missing port"; fi
echo "Parcel, codec pointer and policy checks passed"

cat > "$root/sample" <<'EOF'
Output thread 0xaa, name AudioOut_15, tid 200, type 1 (DIRECT):
  Standby: no
  HAL format: 0xe000000 (AUDIO_FORMAT_DOLBY_TRUEHD)
  Output devices: 0x400 (AUDIO_DEVICE_OUT_HDMI)
  1 Tracks of which 0 are active
    Type     Id Active Client Session Port Id S  Flags   Format Chn mask  SRate ST Usg CT
             12     no     42      73     101 P  0x000 0E000000 0000063F  48000  3   1  1
EOF
echo "topResumedActivity=ActivityRecord{ab12 u0 tv.launcher/.Home t5}" > "$root/tasks"
echo BYPASS > "$root/halmode"
echo 3 > "$root/mode"
echo 100.20 800.00 > "$PROC/uptime"
echo 't9015rate 1' > "$PROC/modules"
touch "$AUDIO_HAL"
echo "dev $AUDIO_HAL rw $GEN_HAL" > "$PROC/1/mounts"
echo '0 0 0' > "$STATE/active_layout"
cp "$root/sample" "$root/audio"
eq "$(paused_output)" "42 73 101"
paused_output 1 | grep -q 'readable, active output=no, paused HDMI matches=1' || die "diagnostic"
if paused_output 1 | grep -q '42 73'; then die "diagnostic exposed client details"; fi
for change in 's/ no / yes /' 's/ P / A /' 's/ P / p /' 's/Standby: no/Standby: yes/' \
	's/DIRECT/MIXER/' 's/HDMI/BLUETOOTH_A2DP/' 's/DOLBY_TRUEHD/PCM_16_BIT/' 's/Port Id/unknown/'; do
	sed "$change" "$root/sample" > "$root/audio"
	eq "$(paused_output)" ""
done
cat "$root/sample" "$root/sample" > "$root/audio"
eq "$(paused_output)" ""
cat "$root/sample" > "$root/audio"
printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
eq "$(paused_output)" ""

# Run the full activity stream for unrelated apps with different codecs.
for pair in "com.stremio.one:DOLBY_TRUEHD" "com.plexapp.android:E_AC3_JOC" "org.example.player:E_AC3_JOC" "org.other.tv:DTS_HD"; do
	app=${pair%:*}
	sed "s/DOLBY_TRUEHD/${pair#*:}/" "$root/sample" > "$root/audio"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	printf '[0,%s/.Video,resume]\n[0,tv.launcher/.Home,resume]\n[0,tv.launcher/.Home,resume]\n' "$app" > "$root/events"
	: > "$root/requests"
	rm -f "$STATE/home.attempt"
	read_activities < "$root/events"
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $app"
done
eq "$(cat "$STATE/home.result")" "PCM requested, release unconfirmed"
read_activities < "$root/events"
eq "$(wc -l < "$root/requests")" 1
echo 130.20 800.00 > "$PROC/uptime"
touch "$root/proxy_error"
read_activities < "$root/events"
eq "$(cat "$STATE/home.result")" "Android player API unavailable"
read_activities < "$root/events"
eq "$(wc -l < "$root/requests")" 2
rm "$root/proxy_error"

# A declined request only cools down that PID/session/port. Switching back
# within 30 seconds must not forget the first player's cooldown either.
echo 145.00 800.00 > "$PROC/uptime"
mkdir "$PROC/50"
printf 'second.app\000' > "$PROC/50/cmdline"
sed -e 's/42 /50 /' -e 's/73 /81 /' -e 's/101 /109 /' "$root/sample" > "$root/audio"
check_home second.app tv.launcher
eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 50 81 second.app"
cp "$root/sample" "$root/audio"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/requests")" 3
sed 's/73 /85 /' "$root/sample" > "$root/audio"
check_home "$app" tv.launcher
eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 42 85 $app"
sed 's/101 /110 /' "$root/sample" > "$root/audio"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/requests")" 5
if grep -Eq '42 73|50 81|second.app' "$STATE/home.attempt"; then die "saved track IDs"; fi
echo 180.00 800.00 > "$PROC/uptime"
if home_cooling_down; then die "expired cooldown reported active"; fi
echo "Independent Home cooldowns for players, sessions and ports passed"

# Launcher sounds can briefly keep another output active. Require two
# matching quiet observations afterward, on this one Home transition.
for busy_at in 1 2; do
	cp "$root/sample" "$root/audio"
	: > "$root/requests"
	: > "$root/busy-waits"
	(
		# shellcheck disable=SC2329 # called by check_home
		sleep() {
			echo wait >> "$root/busy-waits"
			waited=$(wc -l < "$root/busy-waits")
			if [ "$waited" = "$busy_at" ]; then
				printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
			fi
			if [ "$waited" = 3 ]; then cp "$root/sample" "$root/audio"; fi
			if [ "$waited" -le 4 ] && [ -s "$root/requests" ]; then die "early stop"; fi
		}
		read_activities < "$root/events"
	)
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $app"
	eq "$(wc -l < "$STATE/home.attempt")" 1
	rm "$STATE/home.attempt"
done
: > "$root/requests"
printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
(
	waited=0
	# shellcheck disable=SC2329 # called by check_home
	sleep() { printf '%s\n' "$1" >> "$root/checks"; }
	read_activities < "$root/events"
	eq "$(wc -l < "$root/checks")" 6
)
eq "$(cat "$STATE/home.result")" "Skipped (active output)"
(
	waited=0
	# shellcheck disable=SC2329 # called by check_home
	sleep() {
		waited=$((waited+1))
		echo wait >> "$root/pip-waits"
		if [ "$waited" = 2 ]; then
			cp "$root/sample" "$root/audio"
			echo "Task mode=pinned" >> "$root/tasks"
		fi
	}
	read_activities < "$root/events"
	eq "$(wc -l < "$root/pip-waits")" 2
)
sed -i '$d' "$root/tasks"
[ ! -s "$root/requests" ] || die "stop during active audio or PiP"
echo "Bounded Home follow-ups and foreground rechecks passed"
: > "$root/requests"
check_home wrong.app tv.launcher
touch "$STATE/disable_home_recovery"
check_home "$app" tv.launcher
rm "$STATE/disable_home_recovery"
echo "Task mode=pinned" >> "$root/tasks"
check_home "$app" tv.launcher
sed -i '$d' "$root/tasks"
echo 1 > "$root/mode"
check_home "$app" tv.launcher
echo 3 > "$root/mode"
# Playback restarts between observations.
(
	waited=0
	# shellcheck disable=SC2329 # used inside check_home
	sleep() { waited=$((waited+1)); if [ "$waited" = 2 ]; then sed -i 's/ P / A /' "$root/audio"; fi; }
	check_home "$app" tv.launcher
)
[ ! -s "$root/requests" ] || die "unexpected stop request"
if grep -Eq 'stremio|plexapp|other.tv|example.player|tv.launcher|42 73' "$LOG" "$STATE/home.result"; then
	die "saved client information"
fi
printf 'DUMP TIMEOUT\n' >> "$root/audio"
eq "$(paused_output 2)" "AudioFlinger unavailable"
cp "$root/sample" "$root/audio"
cat "$root/sample" >> "$root/audio"
eq "$(paused_output 2)" "Skipped (multiple paused HDMI tracks)"
cp "$root/sample" "$root/audio"
echo "Multi-player Home transitions and exclusions passed"

for change in pcm unloaded; do
	echo "$change" > "$root/race"
	: > "$root/samples"
	check_home "$app" tv.launcher
	eq "$(wc -l < "$root/samples")" 3
	[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "late $change still dispatched"
	echo 3 > "$root/mode"
	echo 't9015rate 1' > "$PROC/modules"
done
rm "$root/race"
echo "Home revalidates mode and live module after the last sample"
cp "$root/tasks" "$root/launcher"
echo "$app" > "$root/return_during_read"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/reads")" 2
[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "returned player still stopped"
grep -q 'foreground' "$STATE/home.result" || die "unreported return to player"
mv "$root/launcher" "$root/tasks"
rm "$root/return_during_read"
echo "Foreground change during final Binder read cancels recovery without cooldown"

# Device reproduction: a paused OFFLOAD track in Stremio still holds the
# transmitter in Dolby TrueHD while another app is actively mixing PCM.
(
	cp "$root/tasks" "$root/home-task"
	cp "$root/audio" "$root/quiet"
	printf 'com.stremio.one\000' > "$PROC/42/cmdline"
	printf '[0,com.stremio.one/.Video,resume]\n[0,tv.launcher/.Home,resume]\n[0,other.app/.Play,resume]\n' > "$root/handoff"
	echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
	cat > "$root/mixer" <<'EOF'
Output thread 0xb, type 0 (MIXER):
  Standby: no
  HAL format: 0x1 (AUDIO_FORMAT_PCM_16_BIT)
  Output devices: 0x400 (AUDIO_DEVICE_OUT_HDMI)
  1 Tracks of which 1 are active
    Type     Id Active Client Session Port Id S  Flags   Format Chn mask  SRate ST Usg CT
             65    yes    142     337     143 A  0x000 00000001 00000003  48000  3   1  3
EOF
	sed 's/(DIRECT)/(OFFLOAD)/' "$root/sample" > "$root/offload"
	echo '73 ENUM 1 Audio I2S to HDMITX Format   Stereo PCM, DTS, > Dolby TrueHD, DTS-HD MA,' >> "$root/offload"
	cat "$root/mixer" "$root/offload" > "$root/audio"
	eq "$(paused_output 2)" "Skipped (active output)"
	eq "$(paused_output 2 1)" "42 73 101"
	paused_output 1 | grep -q 'HDMI transmitter:  Dolby TrueHD' || die "wrong selected format"
	for change in 's/(MIXER)/(DIRECT)/' 's/PCM_16_BIT/E_AC3/' 's/OUT_HDMI/OUT_BLUETOOTH_A2DP/'; do
		sed "$change" "$root/mixer" > "$root/audio"
		cat "$root/offload" >> "$root/audio"
		read_activities < "$root/handoff"
		[ ! -s "$root/requests" ] || die "other output allowed"
	done
	cat "$root/mixer" "$root/offload" > "$root/audio"
	cp "$root/tasks" "$root/next-app"
	for unsafe in 'u0 com.stremio.one/.Video' 'u10 other.app/.Play' 'u0 other.app/.Play mode=pinned'; do
		echo "topResumedActivity=ActivityRecord{ab12 $unsafe t42}" > "$root/tasks"
		read_activities < "$root/handoff"
	done
	mv "$root/next-app" "$root/tasks"
	# A different source package must still match the HDMI track owner.
	check_home other.app tv.launcher
	[ ! -s "$root/requests" ] || die "unsafe handoff"
	read_activities < "$root/handoff"
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
	# The warm helper gets only a confirmed pair. Test both the early
	# path and a slow pause without shortening the fallback waits.
	for timing in early late never returned unloaded pcm; do
		rm -f "$STATE/home.attempt"
		: > "$root/requests"
		: > "$root/waits"
		echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
		cat "$root/mixer" "$root/offload" > "$root/audio"
		if [ "$timing" = late ] || [ "$timing" = never ]; then
			sed -i 's/ P / A /' "$root/audio"
		fi
		(
			# shellcheck disable=SC2329 # used in check_home_candidate
			sleep() {
				echo "$1" >> "$root/waits"
				case "$timing:$(wc -l < "$root/waits")" in
				late:5) sed -i 's/ A  0x000 0E/ P  0x000 0E/' "$root/audio" ;;
				returned:2) echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Video t2}' > "$root/tasks" ;;
				unloaded:2) : > "$PROC/modules" ;;
				pcm:2) echo 0 > "$root/mode" ;;
				esac
			}
			check_home com.stremio.one tv.launcher
		)
		case "$timing" in
		early|late)
			eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
			if [ "$timing" = early ]; then
				eq "$(paste -sd, "$root/waits")" "0.75,0.25,1"
			else
				eq "$(paste -sd, "$root/waits")" "0.75,0.25,0.5,1,2,0.25,1"
			fi ;;
		*) [ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "early request on $timing" ;;
		esac
		echo 3 > "$root/mode"
		echo 't9015rate 1' > "$PROC/modules"
	done
	echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
	sed -e 's/ P / S /' -e 's/Standby: no/Standby: yes/' "$root/offload" > "$root/audio"
	eq "$(paused_output 3)" "Silent track, HDMI still reports a bitstream"
	sed -i 's/Stereo PCM, DTS, > Dolby TrueHD/> Stereo PCM, DTS, Dolby TrueHD/' "$root/audio"
	eq "$(paused_output 3)" "Silent track, HDMI reports PCM"
	echo 'DUMP TIMEOUT' >> "$root/audio"
	eq "$(paused_output 3)" "PCM requested, release unconfirmed"
	# Stremio can immediately allocate a new port with the same session.
	# Standby does not identify the format actually reaching HDMI.
	sed -e 's/101 P /102 I /' -e 's/Standby: no/Standby: yes/' "$root/offload" > "$root/idle"
	cp "$root/idle" "$root/audio"
	eq "$(paused_output 2 1)" "No paused HDMI track"
	eq "$(paused_output 4 1)" "42 73 102"
	for variant in pcm stuck resumed newclient newsession unknown unavailable; do
		rm -f "$STATE/home.attempt"
		: > "$root/requests"
		cat "$root/mixer" "$root/offload" > "$root/audio"
		case "$variant" in
		pcm) sed 's/Stereo PCM, DTS, > Dolby TrueHD/> Stereo PCM, DTS, Dolby TrueHD/' "$root/idle" ;;
		stuck) cat "$root/idle" ;;
		resumed) sed 's/ I / A /' "$root/idle" ;;
		newclient) sed 's/42 /43 /' "$root/idle" ;;
		newsession) sed 's/73 /74 /' "$root/idle" ;;
		unknown) sed '/HDMITX Format/d' "$root/idle" ;;
		unavailable) cat "$root/idle"; echo 'DUMP TIMEOUT' ;;
		esac > "$root/after_seek"
		cat "$root/mixer" >> "$root/after_seek"
		read_activities < "$root/handoff"
		if [ "$variant" = stuck ]; then
			eq "$(wc -l < "$root/requests")" 2
			eq "$(tail -1 "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one 91234"
			grep -q 'Seek fallback' "$STATE/home.result" || die "no fallback diagnosis"
		else
			eq "$(wc -l < "$root/requests")" 1
			if [ "$variant" = pcm ]; then eq "$(cat "$STATE/home.result")" "Seek requested, HDMI reports PCM"; fi
		fi
		! grep -q '91234' "$LOG" "$STATE/home.result" || die "leaked pause timestamp"
	done
	rm "$root/after_seek"
	# Listener restart during a movie, then logcat's header and first Home.
	rm "$STATE/home.attempt"
	: > "$root/requests"
	cp "$root/offload" "$root/audio"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Video t2}' > "$root/tasks"
	# shellcheck disable=SC2329 # simulate the Home event arriving after the first foreground lookup
	sleep() { cp "$root/home-task" "$root/tasks"; }
	printf '%s\n' '--------- beginning of events' '[0,tv.launcher/.Home,resume]' | read_activities
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
	mv "$root/quiet" "$root/audio"
	rm "$STATE/home.attempt"
	: > "$root/requests"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
)
echo "Stremio to Home to active PCM, launcher restart and physical HDMI readback passed"

# Plex unregisters its controller on Home. The active SPDIF path carries
# E-AC3 JOC even while the unused I2S selector already says Stereo PCM.
(
	HDMI_CONFIG=$root/hdmi_config
	printf 'audio source: SPDIF\n' > "$HDMI_CONFIG"
	cp "$root/audio" "$root/pre-plex"
	cp "$root/tasks" "$root/pre-plex-tasks"
	sed -e 's/DOLBY_TRUEHD/E_AC3_JOC/' -e 's/(DIRECT)/(OFFLOAD)/' "$root/sample" > "$root/plex"
	cat >> "$root/plex" <<'EOF'
14 ENUM 1 Audio spdif format   Stereo PCM, DTS, > Dolby Digital Plus, DTS-HD MA,
73 ENUM 1 Audio I2S to HDMITX Format   > Stereo PCM, DTS, Dolby Digital Plus, Dolby TrueHD,
EOF
	cat "$root/mixer" "$root/plex" > "$root/audio"
	paused_output 1 | grep -q 'HDMI transmitter:  Dolby Digital Plus' || die "SPDIF Dolby hidden"
	eq "$(paused_output 4 1)" "42 73 101"
	echo 'audio source: I2S' > "$HDMI_CONFIG"
	eq "$(paused_output 4 1)" PCM
	eq "$(paused_output 5)" ""
	echo 'audio source: unknown' > "$HDMI_CONFIG"
	eq "$(paused_output 4 1)" ""
	echo 'audio source: I2S' > "$HDMI_CONFIG"
	sed 's/> Stereo PCM, DTS, Dolby Digital Plus, Dolby TrueHD/Stereo PCM, DTS, Dolby Digital Plus, > Dolby TrueHD/' "$root/plex" > "$root/audio"
	paused_output 1 | grep -q 'HDMI transmitter:  Dolby TrueHD' || die "wrong I2S selector"
	eq "$(paused_output 5)" candidate
	cat "$root/mixer" "$root/plex" > "$root/audio"
	echo 'audio source: SPDIF' > "$HDMI_CONFIG"
	sed 's/Stereo PCM, DTS, > Dolby Digital Plus/> Stereo PCM, DTS, Dolby Digital Plus/' "$root/audio" > "$root/after_pcm"
	for name in com.plexapp.android com.stremio.one any.new.player; do
		for route in direct home; do
			: > "$root/requests"
			rm -f "$STATE/home.attempt"
			cat "$root/mixer" "$root/plex" > "$root/audio"
			printf '%s:service\000' "$name" > "$PROC/42/cmdline"
			echo 'topResumedActivity=ActivityRecord{ab12 u0 next.video/.Playback t21}' > "$root/tasks"
			{
				printf '[0,%s/.Video,resume]\n' "$name"
				if [ "$route" = home ]; then echo '[0,tv.launcher/.Home,resume]'; fi
				echo '[0,next.video/.Playback,resume]'
			} > "$root/switched"
			read_activities < "$root/switched"
			eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $name"
			eq "$(cat "$STATE/home.result")" "Silent track, HDMI reports PCM"
			eq "$(paused_output 2 1)" "HDMI already reports PCM"
			rm -f "$STATE/home.attempt"
			read_activities < "$root/switched"
			eq "$(wc -l < "$root/requests")" 1
		done
	done
	! grep -Eq 'com.plexapp|any.new|next.video' "$LOG" "$STATE/home.result" || die "leaked player"
	mv "$root/pre-plex" "$root/audio"
	mv "$root/pre-plex-tasks" "$root/tasks"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	rm -f "$root/after_pcm"
	: > "$root/requests"
)
echo "App-independent Home and direct switches, active SPDIF and concurrent PCM passed"

# The second player can keep its own paused output open. Exercise both
# directions, including a new port after a seek and a same-port resume.
(
	printf 'com.plexapp.android\000' > "$PROC/42/cmdline"
	printf 'com.stremio.one:video\000' > "$PROC/50/cmdline"
	sed -e 's/42 /50 /' -e 's/73 /81 /' -e 's/101 /109 /' "$root/offload" > "$root/truehd"
	sed '/ENUM/d' "$root/plex" > "$root/ddp"
	rm -f "$STATE/home.attempt"
	: > "$root/requests"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Player t2}' > "$root/tasks"
	cat "$root/ddp" "$root/truehd" > "$root/audio"
	check_home com.plexapp.android tv.launcher
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.plexapp.android"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.plexapp.android/.Player t1}' > "$root/tasks"
	sed 's/109 P /110 I /' "$root/audio" > "$root/after_seek"
	check_home com.stremio.one tv.launcher
	eq "$(wc -l < "$root/requests")" 3
	eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 50 81 com.stremio.one 91234"
	rm "$root/after_seek" "$STATE/home.attempt"
	: > "$root/requests"
	for change in active unknown same; do
		cat "$root/truehd" > "$root/audio"
		case "$change" in
		active) sed -e 's/0 are active/1 are active/' -e 's/ no / yes /' -e 's/ P / A /' "$root/ddp" ;;
		unknown) sed 's/42 /99 /' "$root/ddp" ;;
		same) sed 's/42 /50 /' "$root/ddp" ;;
		esac >> "$root/audio"
		check_home com.stremio.one tv.launcher
		[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "unsafe second owner: $change"
		if [ "$change" = active ]; then
			eq "$(cat "$STATE/home.result")" "Skipped (active HDMI bitstream)"
			eq "$(paused_for_client 4 com.stremio.one)" ""
			cp "$root/audio" "$root/plex-started"
		fi
	done
	# A destination which starts between confirmations must win, even
	# if the original paused row still looks identical.
	(
		cp "$root/truehd" "$root/audio"
		waited=0
		# shellcheck disable=SC2329 # used by the candidate loop
		sleep() {
			waited=$((waited+1))
			if [ "$waited" = 2 ]; then cp "$root/plex-started" "$root/audio"; fi
		}
		check_home com.stremio.one tv.launcher
		[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "interrupted new bitstream"
		eq "$(cat "$STATE/home.result")" "Skipped (active HDMI bitstream)"
	)
	# A paused older player is still visible when the player we just
	# left takes a little longer to pause. Do not confuse this with an
	# already playing destination, even when both are the same format.
	for transition in active pausing; do
		cp "$root/ddp" "$root/audio"
		sed -e 's/DOLBY_TRUEHD/E_AC3_JOC/' -e 's/Dolby TrueHD/Dolby Digital Plus/' "$root/truehd" > "$root/second-ddp"
		case "$transition" in
		active) sed -e 's/0 are active/1 are active/' -e 's/ no / yes /' -e 's/ P / A /' "$root/second-ddp" ;;
		pausing) sed 's/ P / p /' "$root/second-ddp" ;;
		esac >> "$root/audio"
		(
			waited=0
			# shellcheck disable=SC2329 # playback continues through the first poll
			sleep() {
				waited=$((waited+1))
				if [ "$waited" = 2 ]; then cat "$root/ddp" "$root/second-ddp" > "$root/audio"; fi
			}
			printf '[0,com.stremio.one/.Video,resume]\n[0,com.plexapp.android/.Player,resume]\n' | read_activities
		)
		eq "$(cat "$root/requests")" "/system/bin PausedTrack 50 81 com.stremio.one"
		: > "$root/requests"
		rm "$STATE/home.attempt"
	done
	for head in 00020A0F 00020A0F 00042B00; do
		sed -e 's/Usg CT$/Usg CT  G db  L dB  R dB  VS dB   Server FrmCnt  FrmRdy/' \
			-e "/109 P /s/$/     0     0     0     0  $head  384000  0/" "$root/truehd" > "$root/audio"
		check_home com.stremio.one tv.launcher
	done
	eq "$(wc -l < "$root/requests")" 2
	! grep -Eq '00020A0F|00042B00|com.plexapp|com.stremio' "$STATE/home.attempt" "$STATE/home.result" "$LOG" || die "leaked track"
	rm "$STATE/home.attempt"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	cp "$root/sample" "$root/audio"
	cp "$root/home-task" "$root/tasks"
	: > "$root/requests"
)
echo "Two paused players, both switch directions, late pause, active destination, seek fallback and rapid resume passed"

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

# Exercise real apply/rollback flow. Only eligibility and system I/O are mocked.
compat_check() { return 0; }
mkdir -p "$PROC/asound"
echo AMLAUGESOUND > "$PROC/asound/cards"
settings_overlay_compatible() { return 1; }
HAL_STOCK_CA=$(file_hash "$AUDIO_HAL")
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
echo "Next boot recognizes interrupted Automatic and preserves explicit PCM"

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
