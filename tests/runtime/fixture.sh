# shellcheck shell=busybox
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
# Write only the original bytes at a build's three HAL patch sites. These
# offsets are listed separately from patch_hal so a typo there is caught.
put() { hex2bin "$3" | "$real_bb" dd of="$1" bs=1 seek="$(($2))" conv=notrunc 2>/dev/null; }
make_hal() {
	local code=0x7ab9a gate=0x86f22
	if [ "$2" = us ]; then code=0x7ab92 gate=0x86f1a; fi
	"$real_bb" dd if=/dev/zero bs=1024 count=544 of="$1" 2>/dev/null
	put "$1" 0x37413 5b25733a25645d2061746d6f73203d2025642c206b6579733a205b25735d00
	put "$1" "$code" 95f8c40041f29721
	put "$1" "$gate" 50b1
}
patch_expected() {
	local code=0x7ab9a gate=0x86f22 text=95f8740060b120464ff480719ff0f4ee20444ff0ff31444a7a4401f066fd06e705e7
	if [ "$2" = us ]; then
		code=0x7ab92 gate=0x86f1a text=95f8740060b120464ff480719ff0f0ee20444ff0ff31444a7a4401f066fd06e705e7
	fi
	put "$1" 0x37413 64747368643b00000000000000000000000000000000000000000000000000
	put "$1" "$code" "$text"
	put "$1" "$gate" 00bf
}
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
			if [ -e "$root/choose_during_check" ]; then
				echo check >> "$root/mount_checks"
				if [ "$(wc -l < "$root/mount_checks")" = 2 ]; then
					cp "$root/choose_during_check" "$root/mode"
				fi
			fi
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
			if [ -e failed_read ]; then
				echo 'Result: Parcel(00000000 00000003 )'
				exit 1
			fi
			if [ -e return_during_read ] || [ -e late_output ]; then
				echo read >> reads
				if [ -e late_output ] && [ "$(wc -l < reads)" = "$(cat late_at)" ]; then
					cp late_output audio
					touch destination_started
				fi
				if [ -e return_during_read ] && [ "$(wc -l < reads)" = 2 ]; then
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
			case "$(wc -l < samples):$(cat race)" in
			3:pcm|4:late-pcm|7:retry-pcm) echo 0 > mode ;;
			4:late-auto) echo 1 > mode ;;
			4:late-manual) echo 2 > mode ;;
			4:late-always) echo 4 > mode ;;
			4:late-offline|7:retry-offline) touch binder_down ;;
			4:late-error|7:retry-error) touch failed_read ;;
			4:late-invalid) echo invalid > mode ;;
			4:late-disabled) touch state/disable_home_recovery ;;
			3:unloaded|4:late-unload) : > proc/modules ;;
			4:partial) cat sample; exit 1 ;;
			esac
		fi
		cat audio; echo "digital_audio_mode : $(cat halmode)" ;;
	esac ;;
logcat) cat events ;;
app_process)
	[ -f "$CLASSPATH" ] || exit 2
	[ "$3" = --handoff ] || exit 2
	if [ -e waits ]; then wc -l < waits > vm_start; fi
	read -r pid session pkg retry || exit 3
	[ -n "$pid" ] && [ -n "$session" ] && [ -n "$pkg" ] || exit 3
	IFS= read -r mixers || exit 2
	printf '%s\n' "$mixers" > last_mixers
	if [ -e destination_started ]; then exit 4; fi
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

echo "topResumedActivity=ActivityRecord{ab12 u0 tv.launcher/.Home t5}" > "$root/tasks"
echo BYPASS > "$root/halmode"
echo 3 > "$root/mode"
echo 100.20 800.00 > "$PROC/uptime"
echo 't9015rate 1' > "$PROC/modules"
touch "$AUDIO_HAL"
echo "dev $AUDIO_HAL rw $GEN_HAL" > "$PROC/1/mounts"
echo '0 0 0' > "$STATE/active_layout"
echo running > "$root/audioserver"
echo running > "$root/vendor.audio-hal"
echo running > "$root/droidaudio"
echo 0xffffffc012345678 > "$SECTIONS/.data"
cp tests/runtime/policy.xml "$POLICY"
: > "$root/modes"
: > "$root/requests"
