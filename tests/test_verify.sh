#!/bin/sh
# Execute the generated ADB probe in BusyBox against a private mock filesystem.
set -eu
cd "$(dirname "$0")/.."
SIM=$(mktemp -d)
export SIM
trap 'rm -rf "$SIM"' EXIT
mkdir -p "$SIM/proc/asound" "$SIM/proc/1" "$SIM/sections" "$SIM/state" "$SIM/bin"
cp -R module "$SIM/module"
rm "$SIM/module/customize.sh"
sed -i 's/^description=.*/description=Active./' "$SIM/module/module.prop"
echo 123 > "$SIM/pid"
echo 3 > "$SIM/mode"
echo TEST > "$SIM/codec"
echo 0 > "$SIM/sections/.data"
echo AMLAUGESOUND > "$SIM/proc/asound/cards"
echo 't9015rate 1' > "$SIM/proc/modules"
echo Passthrough_Audio_Config > "$SIM/aml"
cat > "$SIM/policy" <<'EOF'
<audioPolicyConfiguration>
  <mixPort name="compress offload">
  </mixPort>
  <mixPort name="ms12 direct">
  </mixPort>
  <devicePort tagName="HDMI Out" role="sink"/>
  <surroundSound>
    <formats>
    </formats>
  </surroundSound>
</audioPolicyConfiguration>
EOF
cat > "$SIM/bin/sim" <<'EOF'
#!/bin/sh
case "${0##*/}" in
service)
	case "$1" in
	check) echo 'Service media.audio_flinger: found' ;;
	call) [ "$3" = 22 ] || exit 1; echo "Result: Parcel(00000000 0000000$(cat "$SIM/mode") )" ;;
	esac ;;
dumpsys)
	echo 'Output thread 0xb (MIXER):'
	echo 'digital_audio_mode : BYPASS'
	echo "Standby: $(cat "$SIM/standby")" ;;
setprop)
	[ "$*" = 'ctl.restart vendor.audio-hal' ] || exit 1
	echo 234 > "$SIM/pid" ;;
*) exit 1 ;;
esac
EOF
chmod +x "$SIM/bin/sim"
for f in service dumpsys setprop; do ln -s sim "$SIM/bin/$f"; done
echo yes > "$SIM/standby"
python3 -c 'from tools.verify_on_device import probe; import sys; sys.stdout.buffer.write(probe("all"))' > "$SIM/probe"
busybox ash -n "$SIM/probe"
sed '/^verify_device </,$d' "$SIM/probe" > "$SIM/test"
cat >> "$SIM/test" <<'EOF'
MODDIR=$SIM/module
BB=$(busybox which busybox)
SYS=$SIM/bin
PROC=$SIM/proc
SECTIONS=$SIM/sections
STATE=$SIM/state
PENDING=$STATE/pending
FAILED_BUILD=$STATE/lock
LOG=$STATE/log
T9015_KO=$SIM/codec
AUDIO_HAL=$SIM/hal
echo "$TRUEHD_PROP" > "$AUDIO_HAL"
HAL_PATCHED_US=$(file_hash "$AUDIO_HAL")
POLICY=$SIM/policy
AML_CONFIG=$SIM/aml
AMLADECS=$SIM/wrapper
DTS_LIB=$MODDIR/hal/libHwAudio_dtshd.so
SUPPORTED_BUILDS="jarvis2|$(uname -r)|$(file_hash "$T9015_KO")"
id() { echo 0; }
resetprop() { exit 5; }
watcher_alive() { return 0; }
listener_alive() { return 0; }
sleep() { :; }
getprop() {
	case "$1" in
	ro.product.device) echo jarvis2 ;;
	init.svc.droidaudio) if [ ! -e "$SIM/hidden" ]; then echo running; fi ;;
	init.svc.*) echo running ;;
	init.svc_debug_pid.*) cat "$SIM/pid" ;;
	sys.boot_completed) echo 1 ;;
	"$TRUEHD_PROP") echo true ;;
	"$FORCEDDP_PROP") echo false ;;
	esac
}
awk -f "$MODDIR/common/policy.awk" "$SIM/policy" > "$SIM/complete" || exit 2
POLICY=$SIM/complete
dd if=/dev/zero bs=69612 count=1 of="$AMLADECS" 2>/dev/null
for pair in 6490:4ff04060 64b6:0821 64be:00bf00bf00bf; do
	hex2bin "${pair#*:}" | dd of="$AMLADECS" bs=1 seek="$((0x${pair%:*}))" conv=notrunc 2>/dev/null
done
for f in "$AUDIO_HAL" "$AMLADECS" "$DTS_LIB"; do echo "dev $f rw" >> "$PROC/1/mounts"; done
echo '0 0 1' > "$STATE/active_layout"
# Use ordinary files in place of nsenter in this private mount simulation.
GEN_HAL=$AUDIO_HAL
GEN_AMLADECS=$AMLADECS
GEN_DTS_LIB=$DTS_LIB
mount_matches() { mounted "$2" && "$BB" test "$1" -ef "$2"; }
(verify_device) > "$SIM/report" || { cat "$SIM/report"; exit 3; }
grep -q 'Verification passed.' "$SIM/report" || exit 4
# An older policy can be repaired in preflight but is incomplete after reboot.
sed '/name="dts raw"/d' "$SIM/complete" > "$SIM/old-policy"
(POLICY=$SIM/old-policy; command_name=preflight; verify_device) > "$SIM/report" || exit 22
if (POLICY=$SIM/old-policy; command_name=postflash; verify_device) > "$SIM/report"; then exit 23; fi
grep -q 'FAIL  Complete HDMI policy' "$SIM/report" || exit 24
# The v2.4 policy has full DTS profiles but only one open offload slot.
sed 's/ maxOpenCount="2" maxActiveCount="1"//g' "$SIM/complete" > "$SIM/single-slot"
(POLICY=$SIM/single-slot; command_name=preflight; verify_device) > "$SIM/report" || exit 25
if (POLICY=$SIM/single-slot; command_name=postflash; verify_device) > "$SIM/report"; then exit 26; fi
grep -q 'FAIL  Complete HDMI policy' "$SIM/report" || exit 27
if (GEN_HAL=$SIM/aml; verify_device) > "$SIM/report"; then exit 20; fi
grep -q 'FAIL  Boot mount layout' "$SIM/report" || exit 21
touch "$SIM/hidden"
if (command_name=preflight; verify_device) > "$SIM/report"; then exit 18; fi
grep -q 'FAIL  init.svc.droidaudio' "$SIM/report" || exit 19
rm "$SIM/hidden"
[ "$(cat "$SIM/pid")" = 123 ] || exit 6
if (SUPPORTED_BUILDS=unsupported; verify_device) >/dev/null; then exit 7; fi
if (command_name=recovery; echo no > "$SIM/standby"; verify_device) >/dev/null; then exit 8; fi
[ "$(cat "$SIM/pid")" = 123 ] || exit 9
(command_name=recovery; echo yes > "$SIM/standby"; verify_device) >/dev/null || exit 10
[ "$(cat "$SIM/pid")" = 234 ] || exit 11
echo 1 > "$SIM/mode"
(verify_device) > "$SIM/report" || exit 12
grep -q 'Automatic selected' "$SIM/report" || exit 13
for phase in 3 3:auto 3:auto:120 0:auto:120 4:3:120 2; do
	echo "$phase" > "$STATE/refresh.pending"
	if (verify_device) > "$SIM/report"; then exit 16; fi
	grep -q 'Unfinished Passthrough refresh' "$SIM/report" || exit 17
done
rm "$STATE/refresh.pending"
echo damage >> "$MODDIR/common/PausedTrack.jar"
if (verify_device) > "$SIM/report" 2>&1; then exit 14; fi
grep -q 'Installed files differ' "$SIM/report" || exit 15
echo "ADB probe passed simulated compatibility, hashes, modes, restart and failure checks"
EOF
busybox ash "$SIM/test"
