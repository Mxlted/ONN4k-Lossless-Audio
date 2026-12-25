. "$MODPATH/common/compat.sh"
. "$MODPATH/common/dtshd.sh"

ui_print "- onn 4K Pro Lossless Audio Passthrough"
ui_print "- TrueHD/Atmos + DTS-HD MA/DTS:X"
ui_print "- Checking device and firmware"

[ -x "$BB" ] || abort "! Magisk BusyBox is missing."
if [ -d /data/adb/modules/onn_truehd_passthrough ] &&
   [ ! -e /data/adb/modules/onn_truehd_passthrough/disable ] &&
   [ ! -e /data/adb/modules/onn_truehd_passthrough/remove ]; then
	abort "! Disable the older TrueHD module and reboot before installing."
fi
if ! compat_check; then
	ui_print "! $COMPAT_REASON"
	abort "! Not installed: this build is not supported. Nothing was changed."
fi
if [ "$(getprop sys.boot_completed)" = 1 ]; then
	droidaudio_running || abort "! Cannot confirm init.svc.droidaudio is running. Check the service before installing."
fi

# Try the boot-time patch on a scratch copy. During an upgrade the running
# module's mount hides the stock HAL, so the next boot checks it instead.
case "$(file_hash "$AUDIO_HAL")" in
"$HAL_STOCK_CA"|"$HAL_STOCK_US")
	patch_hal "$AUDIO_HAL" "$MODPATH/hal/check.so" || abort "! Could not patch a copy of the audio HAL. Nothing was changed."
	rm -f "$MODPATH/hal/check.so" ;;
esac

ui_print "- Supported: $(getprop ro.product.device), kernel $(uname -r)"
ui_print "- Nothing is written to system partitions. Changes are made"
ui_print "  in memory after each boot."
ui_print "- First install selects Passthrough. Upgrades keep your"
ui_print "  output mode. Use Action to check it after reboot."
ui_print "- To turn it off: disable or remove it in Magisk and reboot."
ui_print "- App switching restores PCM after a player pauses passthrough."
ui_print "  Return to your player and press Play to resume."

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/common/PausedTrack.jar" 0 0 0444
