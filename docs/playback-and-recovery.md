# Playback and recovery for v2.4

[Install](#install) · [Home recovery](#audio-after-pressing-home) · [HAL recovery](#hal-recovery) · [ADB verification](#adb-verification) · [Removal](#removing-it)

This release, earlier test builds and [upstream v2.3](https://github.com/kushmint/ONN4k-Lossless-Audio/releases/tag/v2.3)
share a Magisk module ID. The internal version code for v2.4 is 16, so it
can replace test builds up to v2.13-test.

## Install

1. Check your [firmware](../README.md#tested-on) and make sure Magisk is installed.
   Existing **Lossless Audio Passthrough** installs update in place.
   If you use the older **TrueHD/Atmos Passthrough** module, disable it and reboot first.
2. Download [onn-lossless-passthrough-v2.4.zip](https://github.com/Mxlted/ONN4k-Lossless-Audio/releases/download/v2.4/onn-lossless-passthrough-v2.4.zip)
   or run `python build-zip.py` from the v2.4 checkout. Flash the module ZIP
   in Magisk and reboot.
3. Audio cuts out briefly while the module restarts the audio services.
   Check the module description after boot. On a fresh install the module
   selects Passthrough. On subsequent boots it keeps your DroidAudio output
   mode. If you see PCM or Automatic after startup, open
   **Action** and select **Passthrough** for lossless output. Android's
   surround format settings are separate.

### Startup recovery

Allow about a minute after reboot before opening a movie. The module waits
15 seconds after Android reports boot complete, then checks service readiness.
On the US box, Android's `audioserver.rc` starts the audio HAL when audioserver
stops. The module checks for that delayed start before switching files and
again before starting audio. If only the HAL came back, the module can stop
it once and verify the files before proceeding. A repeated restart or a
restart during a bind still fails the switch. The log records service states
and process IDs if a restart check fails.

If Android shows Passthrough but the receiver stays on PCM, check the module
description and [ADB diagnostics](#adb-verification). A failed startup can
leave the selection intact while the stock HAL runs in AUTO. A working
installation should report an active module and `Passthrough (HAL: BYPASS)`.
PCM while the launcher is idle is normal. Check the HDMI format during playback.

An interrupted apply disables the module at the next boot. Check
`/data/adb/onn_lossless/apply.log` before re-enabling it. A failed staging
or apply attempt also records the firmware fingerprint and module version
code. If the description says the previous attempt failed, review the log,
tap **Action** once to clear that lock and reboot. Action leaves live audio
alone in this case. A different firmware or module version gets a new check.
The same compatibility and mount checks always apply.

If the description reports **Rollback incomplete**, the module disables
itself and keeps the boot guard. Audio may remain stopped. Reboot with the
module disabled to drop the temporary mounts before investigating the log.
The first boot after re-enabling may still trip the interrupted-boot guard.

## Audio after pressing Home

**Press Home, open the other app, then return to Stremio and press Play.**
On the US onn 4K Pro, Stremio 1.14.1 can keep HDMI in TrueHD even while
SmartTube is playing PCM. When Stremio has just paused a seekable video,
the module asks it to seek back up to two seconds, waits 100 ms, then requests
the original position. This lets the player release HDMI while keeping the
video open. It can briefly rebuffer. The module never sends Play.

The seek requires a known duration, a pause timestamp at most 15 seconds
old and at least one second on either side of the position. If you return
during the seek you may land up to two seconds earlier. A player can
also round seeks to a nearby keyframe.

**Stop fallback** — For ineligible videos the existing targeted Stop still
applies. After a seek, Stop requires two further matching checks showing
HDMI still carrying a bitstream, an inactive output for the same client and
audio session, and an unchanged pause timestamp. If the output can't be
verified, the module leaves the session alone. A Stop can mean backing out
and reopening the title. See the [device findings and sources](stremio-resume.md).

Home recovery is enabled by default. The listener watches the owner profile
for a transition to the default launcher. The Android launcher
lookup runs with standard input redirected away from the event pipe. On the
tested firmware, passing that pipe to Android caused repeated
`No default launcher` failures.

The module needs two consecutive observations of the same paused, non-standby
HDMI bitstream from the app just left. Passthrough must still be selected.
Recovery skips picture-in-picture and ambiguous matches.

- For Stremio (`com.stremio.one`), the helper starts in parallel with the
  checks. The first check starts after 750 ms. A match gets a second check
  after 250 ms. If pausing takes longer, the interval grows to two seconds,
  with up to seven checks. Opening another app through Home or
  starting HDMI mixer PCM there can proceed during the checks. The helper
  verifies Stremio is out of view, its local session and AudioTrack are
  both paused and their owner IDs match. Only that session receives
  [playback commands](https://developer.android.com/reference/android/media/session/MediaController.TransportControls#seekTo(long)).
  Returning to Stremio or resuming playback during the checks cancels recovery.
- For other players, the module checks every two seconds, up to four times.
  Home must stay in front and all outputs must be idle.
  The helper asks Android to stop just the matching paused AudioTrack.
  Players without an Android player proxy may require Back as before.

The module sends no global media keys, kills no apps and does not restart
audio on Home. The result log omits app names and media titles.
When available, diagnostics show the HDMI transmitter's selected format.
Android's privileged player APIs, event logs and dump formats vary. After a recovery
attempt (including an unavailable proxy), the listener waits 30 seconds
before trying **that track** again. Other players, sessions and ports remain
eligible. The cooldown file stores uptime and a digest of the PID, session
and port. Expired entries are ignored and pruned on the next attempt.
Rebooting clears the file. A supervisor checks both ends of the event stream
and backs off between repeated failures.

To disable just this behavior, run the following from a connected computer.
Remove the marker to turn it back on. Allow a monitor interval for restart
before switching from a player to Home again.

```sh
adb shell "su -c 'touch /data/adb/onn_lossless/disable_home_recovery'"
```

### Checking a device

1. Play a TrueHD/Atmos or DD+ Atmos clip. Check the receiver format. Press
   Home during playback and wait about ten seconds. Try navigation sounds
   and stereo audio in a second app. Repeat with a quick jump from Home to
   a second app. Return to the same clip and press Play. Check sync and
   the receiver format. If the fallback ran, reopen the clip if needed.
2. Repeat with DTS-HD, a different player, a normal Back exit and PCM. Check
   that pausing in the foreground, jumping back immediately, picture-in-picture
   and actual background playback are left alone.
3. If silent, run this **read-only** check while still on Home and again after
   exiting with Back. It prints the output format, activity, paused match count
   and recent module log. Compare with recovery disabled if resume is affected.

```sh
adb shell "su -c '/data/adb/magisk/busybox sh /data/adb/modules/onn_lossless_passthrough/action.sh --diagnose'"
```

## HAL recovery

Magisk's normal **Action** button also opens sound settings. If DroidAudio
reports Passthrough but the HAL has restarted in AUTO, Action can refresh
the setting. After startup, the monitor checks the HAL process ID about
every 15 seconds. It checks the mode on startup, after a restart and about
once a minute even if the PID stays the same or is hidden. Waiting for services costs
no attempts. Three failed refreshes for one HAL pause further toggles until
recovery or a restart. The monitor also limits new refreshes to three in
any two minutes across HAL restarts. To opt out of automatic HAL recovery,
create `/data/adb/onn_lossless/disable_hal_recovery`. Remove it to resume.

Before switching through Automatic, the module saves `refresh.pending`.
An explicit refusal clears that attempt even if Binder then stops replying.
If the request may be queued, the monitor keeps checking. Within a boot,
an unobserved request expires on the first readable check at or after
90 seconds. After observing Automatic in time, the module keeps a separate
restore record across outages and reboots. It restores Passthrough even during
the toggle cooldown. If the restore fails, it waits about a minute between
attempts. After three failed writes it keeps the record and stops writing,
even across HAL restarts. **Action** shows the pending state and can retry.
Selecting PCM, Manual or Always cancels the pending restore. To choose
Automatic intentionally, wait for the pending indicator to clear. While a
refresh is pending, Automatic looks like the module's temporary selection.

## ADB verification

From this checkout, with root allowed for ADB, use the following read-only
commands before installation and after reboot. The tool streams checks to
[Magisk BusyBox](https://topjohnwu.github.io/Magisk/guides.html#busybox)
using [ADB shell](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/docs/user/adb.1.md).
It checks live file hashes against this checkout. Keep the exact files you
flashed. Add `-s SERIAL` to target one device or `-o report.txt` to save a
new report. Set `ADB` if the executable is outside PATH and the SDK folder.

```sh
python tools/verify_on_device.py preflight
python tools/verify_on_device.py postflash
```

Preflight checks the visible firmware, DroidAudio service state and Binder
reply, stock wrapper patch sites and an in-memory policy edit. It does not
stop a service to test control. An existing mount can hide a stock file until reboot.
Postflash checks the module, expected mounts and file identities, live patches,
service readiness, output mode and listeners. `all` combines both. A missing DTS pair fails the full
lossless check even when the module successfully fell back to DTS Core.

**Optional disruptive test** — after a clean postflash check, stop playback.
`python tools/verify_on_device.py recovery --confirm-mutate` requests one
HAL restart and verifies the new process, selected mode and BYPASS when
Passthrough is selected. This interrupts system audio. It needs a visible
HAL PID and an enabled monitor. It cannot establish receiver lock or
confirm the Home fix.

## Known limitations

- **DTS core-only tracks** (plain DTS 5.1, no HD extension) are sent as a DTS-HD
  burst by the replacement decoder. Receivers show them as plain DTS.
  The decoder limits bursts to 32 KiB. A DTS-HD
  frame too large for its period uses its complete core when available.
  Without a usable core the packer caps the payload at the space
  available, which can cause a dropout. Rare 1024-sample frames still
  use 512-sample timing and can break up.
- **Fragmented DTS input** uses a 32 KiB buffer with 12 extra bytes for
  checking a possible new header on a sequential stream.
  A partial frame consumes input with zero output until it can be framed.
  The vendor wrapper's handling of this and partially consumed input needs
  on-device testing. A split exactly after a complete core, its full padding
  or a complete extension can look like the end of a packet. The decoder
  sends a playable unit immediately when no subsequent header or incomplete
  padding is visible. A separate extension can then produce a second burst.
  Without a decoder reset or a recognizable new header, the library has no
  separate signal that the player has sought to another position.
  A possible header at the very end can delay the last burst until more
  input arrives. An odd-length little-endian frame ending in zero followed
  by a single sync byte can look identical to a padded final word. The
  decoder favors the padded word, which can lose the following sync.
- On upgrades, Automatic selected before the module runs is kept. A switch
  to Automatic during HAL startup, settling or DroidAudio restart looks
  identical to a firmware reset, so the earlier selection wins. Choose
  Automatic after startup and after any pending refresh clears. A queued
  write that arrives after the 90-second wait can still change the selection.
  Startup and rollback use separate bounded readback checks. A vendor write
  can outlive those checks, and a hidden PID can mask a service restart.

See also the [format and player limitations](../README.md#known-limitations).

## Removing it

Disable or remove this module in Magisk and reboot. If Magisk's UI is
unavailable and root ADB still works, disable just this module.

```
adb shell "su -c 'touch /data/adb/modules/onn_lossless_passthrough/disable'"
adb reboot
```

Uninstall captures the original DroidAudio mode before the module files go
away. The worker allows up to 150 two-second boot waits and 30 service
attempts, and restores only if Passthrough or the module's unfinished
temporary Automatic setting is selected. A new install or a different
selected mode cancels the restore. Disabling alone does not
run the uninstall worker. If needed, choose Automatic in the sound menu
before disabling or uninstalling.

## Rebuilding the decoder and Home helper

Run these commands from the repository root. The ARM decoder needs Clang,
LLD, llvm-nm and llvm-strip. The Home helper needs JDK 11 or newer and
the Android SDK build tools with d8 and zipalign.

```sh
sh src/dtshd/build.sh --install
python3 src/recovery/build.py
python3 build-zip.py
```

The decoder and its tests build on [volturra’s implementation](https://github.com/volturra/ONN4k-Lossless-Audio/tree/81ca10f20e110dd80cbdc611f13e3e91464007ba).
The same project informed the startup, monitoring, verification and uninstall changes.

## Host tests

The runtime tests run entirely in a temporary directory with simulated Android
commands. The C test uses the host compiler and sanitizers, including a
sweep of 50,048 split positions and small seek prefixes with 1–16 bytes
left in the old frame in both byte orders. The Java test
uses simulated players, tasks and media sessions. These tests cannot establish receiver lock or confirm
that a particular player resumes cleanly.

```sh
python3 -m unittest discover -v tests
busybox ash tests/test_runtime.sh
busybox ash tests/test_lifecycle.sh
busybox ash tests/test_verify.sh
mkdir -p build/test
clang -std=c11 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all tests/test_dtshd.c src/dtshd/dtshd_passthrough.c -o build/test/dts
build/test/dts
javac --release 11 -d build/test src/recovery/PausedTrack.java tests/PausedTrackTest.java
java -cp build/test PausedTrackTest
```
