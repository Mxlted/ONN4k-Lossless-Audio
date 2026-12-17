# Appended to the module's local compat.sh, mode.sh and dtshd.sh by verify_on_device.py.
# preflight, postflash and all do not invoke apply, patch files or change modes.
failures=0
fail_check() { echo "FAIL  $*"; failures=$((failures+1)); }
check() {
	local label=$1
	shift
	if "$@"; then echo "PASS  $label"; else fail_check "$label"; fi
}

wrapper_matches() {
	[ -f "$AMLADECS" ] && [ -f "$DTS_LIB" ] && [ "$(wc -c < "$AMLADECS")" -eq 69612 ] &&
		[ "$(bytes_at "$AMLADECS" $((0x6490)) 4)" = "$1" ] &&
		[ "$(bytes_at "$AMLADECS" $((0x64b6)) 2)" = "$2" ] &&
		[ "$(bytes_at "$AMLADECS" $((0x64be)) 6)" = "$3" ]
}

preflight() {
	echo "Preflight for $expected_version"
	if [ -d /data/adb/modules/onn_truehd_passthrough ] &&
	   [ ! -e /data/adb/modules/onn_truehd_passthrough/disable ] &&
	   [ ! -e /data/adb/modules/onn_truehd_passthrough/remove ]; then
		fail_check "Disable the older TrueHD module before installing"
	fi
	check "resetprop available" command -v resetprop
	check "Codec driver, sound card and DroidAudio ready" compat_runtime
	check "PID 1 mount table readable" test -r "$PROC/1/mounts"
	if mounted "$AUDIO_HAL"; then
		echo "WARN  Existing HAL mount. Underlying stock files will be checked on reboot."
	else
		case "$(file_hash "$AUDIO_HAL")" in
		"$HAL_STOCK_US"|"$HAL_STOCK_CA") echo "PASS  Pinned stock HAL" ;;
		*) fail_check "Stock HAL hash mismatch" ;;
		esac
	fi
	if mounted "$AMLADECS"; then
		echo "WARN  Existing decoder wrapper mount. Recheck after reboot."
	elif ! wrapper_matches 4ff03060 0221 18bf4bf68033; then
		echo "WARN  Stock DTS wrapper does not match. Expect DTS Core only."
	else
		echo "PASS  DTS wrapper size and all three stock patch sites"
	fi
	if "$BB" awk "$policy_awk" "$POLICY" | "$BB" awk -v verify=1 "$policy_awk"; then
		echo "PASS  In-memory policy dry run"
	else
		fail_check "Unrecognized audio policy"
	fi
}

postflash() {
	local mode hal
	echo "Postflash for $expected_version"
	check "Module enabled" module_enabled
	check "Installed module ID" grep -Fxq 'id=onn_lossless_passthrough' "$MODDIR/module.prop"
	check "Installed version" grep -Fxq "version=$expected_version" "$MODDIR/module.prop"
	check "Installed version code" grep -Fxq "versionCode=$expected_code" "$MODDIR/module.prop"
	if (cd "$MODDIR" && printf '%s\n' "$expected_files" | "$BB" sha256sum -c - >/dev/null); then
		echo "PASS  Installed files match local build"
	else
		fail_check "Installed files differ from this build"
	fi
	check "Boot guard cleared" test ! -e "$PENDING"
	if refresh_pending; then fail_check "Unfinished Passthrough refresh. Recheck after DroidAudio returns or use Action to retry."; fi
	if locked_out; then fail_check "Locked out after an earlier failure"; fi
	check "Kernel helper loaded" helper_loaded
	check "HAL mounted" mounted "$AUDIO_HAL"
	check "Boot mount layout and file identities" module_running
	case "$(file_hash "$AUDIO_HAL")" in
	"$HAL_PATCHED_CA"|"$HAL_PATCHED_US") echo "PASS  Live HAL matches a pinned patch" ;;
	*) fail_check "Patched HAL not visible" ;;
	esac
	check "TrueHD enabled" test "$(getprop "$TRUEHD_PROP")" = true
	check "Forced DD+ off" test "$(getprop "$FORCEDDP_PROP")" = false
	check "Complete HDMI policy including 7.1 DTS and two open / one active on both mix ports" "$BB" awk -v verify=1 "$policy_awk" "$POLICY"
	check "Passthrough settings" grep -q Passthrough_Audio_Config "$AML_CONFIG"
	check "DTS wrapper mounted" mounted "$AMLADECS"
	check "DTS wrapper patch sites" wrapper_matches 4ff04060 0821 00bf00bf00bf
	check "DTS decoder mounted" mounted "$DTS_LIB"
	check "Live DTS decoder matches module" cmp -s "$DTS_LIB" "$MODDIR/hal/libHwAudio_dtshd.so"
	check "Supervisor running" watcher_alive
	if [ -e "$STATE/disable_home_recovery" ]; then
		echo "INFO  Home recovery disabled by user"
	else
		check "Home listener running" listener_alive
	fi
	mode=$(digital_mode_get)
	hal=$(hal_mode)
	case "$mode" in
	3) check "HAL in BYPASS" test "$hal" = BYPASS ;;
	0|1|2|4) echo "WARN  $(mode_name "$mode") selected. Select Passthrough for lossless output." ;;
	*) fail_check "DroidAudio mode unavailable" ;;
	esac
	if [ -r "$STATE/home.result" ]; then echo "Last Home check: $(cat "$STATE/home.result")"; fi
	if [ -f "$LOG" ]; then
		grep -E ' (HAL monitor:|Home:|Home listener exited|FAILED:)' "$LOG" | tail -n 8
	fi
}

# One explicit live test. Ask init to restart the HAL atomically so an ADB
# disconnect cannot strand a stopped service. Leave the user's mode untouched.
recovery() {
	local before after selected current elapsed=0
	[ "$failures" = 0 ] || { fail_check "Restart skipped after failed checks"; return; }
	if [ -e "$STATE/disable_hal_recovery" ] || ! before=$(service_pid vendor.audio-hal) ||
	   ! selected=$(digital_mode_get) || ! module_running; then
		fail_check "Need the enabled HAL monitor, a readable PID and a live module"
		return
	fi
	if ! "$SYS/dumpsys" -t 4 media.audio_flinger | "$BB" awk '
		/^Output thread / {outputs++; output=1}
		/^Input thread / {output=0}
		output && /Standby: yes/ {idle++}
		/Tracks of which [1-9]|DUMP.*TIMEOUT|may be deadlocked|Standby: no/ {busy=1}
		END {exit !(outputs && outputs == idle && !busy)}'; then
		fail_check "Audio active or unavailable. Stop playback before recovery."
		return
	fi
	echo "Restarting vendor.audio-hal once and waiting for recovery"
	"$SYS/setprop" ctl.restart vendor.audio-hal || { fail_check "Restart refused"; return; }
	while [ "$elapsed" -lt 90 ]; do
		sleep 3
		elapsed=$((elapsed+3))
		after=$(service_pid vendor.audio-hal)
		if [ -z "$after" ] || [ "$after" = "$before" ] || ! audio_ready; then continue; fi
		current=$(digital_mode_get)
		[ "$current" = "$selected" ] || continue
		if [ "$selected" != 3 ] || [ "$(hal_mode)" = BYPASS ]; then
			echo "PASS  New HAL is ready with $(mode_name "$selected") preserved"
			return
		fi
	done
	fail_check "Recovery unconfirmed. Check Magisk Action."
}

verify_device() {
	if [ "$(id -u)" != 0 ] || [ ! -x "$BB" ]; then echo "Magisk root required"; return 1; fi
	if ! compat_check; then echo "FAIL  $COMPAT_REASON"; return 1; fi
	echo "PASS  Supported device, kernel, codec and $(hal_variant) HAL"
	check "Android boot complete" test "$(getprop sys.boot_completed)" = 1
	check "Android audio services ready" audio_ready
	check "init.svc.droidaudio visible and running" droidaudio_running
	if [ -r /sys/class/amhdmitx/amhdmitx0/aud_cap ]; then
		grep -Ei 'DTS|TrueHD|MAT|Dolby' /sys/class/amhdmitx/amhdmitx0/aud_cap | head -n 12
	fi
	case "$command_name" in
	preflight) preflight ;;
	postflash) postflash ;;
	all) preflight; postflash ;;
	recovery) postflash; recovery ;;
	*) return 1 ;;
	esac
	[ "$failures" = 0 ] || return 1
	echo "Verification passed."
}
verify_device </dev/null || exit 1
