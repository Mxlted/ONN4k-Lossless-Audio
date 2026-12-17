#!/system/bin/sh
MODDIR=$(cd "$(dirname "$0")" && pwd) || exit 1
. "$MODDIR/common/compat.sh"
. "$MODDIR/common/home.sh"
. "$MODDIR/common/dtshd.sh"
. "$MODDIR/common/mode.sh"

yes_no() { if "$@"; then echo yes; else echo no; fi; }

if [ "${1:-}" != --diagnose ]; then
	if locked_out; then
		if [ -e "$PENDING" ] || ! module_enabled; then
			echo "Check the boot guard and enable the module before retrying."
			exit 1
		fi
		rm -f "$FAILED_BUILD" || exit 1
		log "Manual retry requested for next boot"
		echo "Retry scheduled. Reboot to run the firmware checks and try again."
		exit 0
	fi
	if check_running; then
		if recover_bypass; then
			echo "Restored Passthrough after HAL reset."
		elif [ "$?" != 2 ]; then
			echo "Could not confirm HAL Passthrough."
		fi
		update_output_status
	fi
	"$SYS/am" start -n "$SOUND_ACTIVITY" >/dev/null 2>&1 &&
		echo "Opened onn's sound menu on the TV." && echo
fi

echo "onn 4K Pro Lossless Audio Passthrough"
echo
if compat_check; then echo "Firmware:          supported"; else echo "Firmware:          $COMPAT_REASON"; fi
echo "Apply locked out:  $(yes_no locked_out)"
echo "Apply pending:     $(yes_no test -e "$PENDING")"
echo "Audio ready:       $(yes_no audio_ready)"
echo "Supervisor alive:  $(yes_no watcher_alive)"
echo "HAL opt-out:       $(yes_no test -e "$STATE/disable_hal_recovery")"
echo "Refresh pending:   $(yes_no refresh_pending)"
echo "HAL PID:           $(service_pid vendor.audio-hal || echo unavailable)"
echo "192 kHz helper:    $(yes_no helper_loaded)"
echo "HAL mounted:       $(yes_no mounted "$AUDIO_HAL")"
echo "Live layout valid: $(yes_no module_running)"
echo "DTS wrapper mount: $(yes_no mounted "$AMLADECS")"
echo "DTS decoder mount: $(yes_no mounted "$DTS_LIB")"
echo "TrueHD switch:     $(getprop "$TRUEHD_PROP")"
echo "Force DD+:         $(getprop "$FORCEDDP_PROP")"
echo "TrueHD in formats: $(yes_no surround_has_truehd "$POLICY")"
echo "DTS-HD in formats: $(yes_no surround_has_dtshd "$POLICY")"
echo "Hidden options:    $(yes_no grep -q Passthrough_Audio_Config "$AML_CONFIG")"
echo "Output mode:       $(mode_name "$(digital_mode_get)") (HAL: $(hal_mode))"
echo "DTS-HD profile:    $("$SYS/dumpsys" -t 4 media.audio_policy 2>/dev/null | grep -q 'AUDIO_FORMAT_DTS_HD' && echo yes || echo no)"
echo "Home opt-out:      $(yes_no test -e "$STATE/disable_home_recovery")"
echo "Home listener:     $(yes_no listener_alive)"
echo "Recent Home try:   $(yes_no home_cooling_down)"
echo "Last Home check:   $(cat "$STATE/home.result" 2>/dev/null || echo none)"
launcher=$(home_package)
echo "Launcher resolved: $(yes_no test -n "$launcher")"
if [ -n "$launcher" ]; then
	echo "Home without PiP:  $(yes_no test "$(foreground_package)" = "$launcher")"
fi
paused_output diagnose
echo
echo "Last log lines:"
tail -n 8 "$LOG" 2>/dev/null | sed 's/data_base=0x[0-9a-fA-F]*/data_base=redacted/g'
