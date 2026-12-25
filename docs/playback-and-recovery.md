# Playback and recovery

[Install](#install) · [Home recovery](#audio-after-pressing-home) · [HAL recovery](#hal-recovery) · [ADB verification](#adb-verification) · [Removal](#removing-it)

This release, earlier test builds and [upstream v2.3](https://github.com/kushmint/ONN4k-Lossless-Audio/releases/tag/v2.3)
share a Magisk module ID. Flash v2.4.3 (Magisk version code 25) over an
existing Lossless Audio Passthrough installation to update in place.

## Install

1. Check your [firmware](../README.md#tested-on) and make sure Magisk is installed.
   Existing **Lossless Audio Passthrough** installs update in place.
   If you use the older **TrueHD/Atmos Passthrough** module, disable it and reboot first.
2. Download [onn-lossless-passthrough-v2.4.3.zip](https://github.com/Mxlted/ONN4k-Lossless-Audio/releases/download/v2.4.3/onn-lossless-passthrough-v2.4.3.zip)
   or run `python build-zip.py` from the v2.4.3 checkout. Flash the module
   ZIP in Magisk and reboot.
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

Before stopping audio services, the module checks that Magisk still
enables the module and that the boot guard sync succeeded. A disable or removal
request during startup cancels the attempt. If service stops have begun, the
module rolls back. Cancellation does not lock out the firmware.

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

**Press Home, open the other app, then return to your player and press Play.**
The listener also checks direct app switches. Some paused players keep a
Dolby or DTS stream open on HDMI. A stereo app can be playing normally in
Android while the receiver is still locked to the previous format.

### Switching between passthrough players

Start the second title normally. The audio policy lets
two clients hold separate outputs on each of the `compress offload` and
`ms12 direct` profiles. Each profile permits one active stream at a time.
This lets a paused player keep its output while the next player starts.
The limits on tunneled, mixer and direct PCM outputs are unchanged.

If two bitstreams are paused, the listener checks for a single track
belonging to the app just left. It waits for that player to finish pausing.
If another player is already sending a bitstream, the listener leaves it
alone. An unknown owner or two matching paused tracks in the same app
cancel recovery. Keeping three passthrough players open on the same profile
can still exhaust the two slots. Close an unused title with Back if needed.
See [the Plex and Stremio test](stremio-resume.md#switching-from-plex-to-stremio).

### How the module chooses a recovery method

The listener uses the app you just left, its audio track and its available
controls. There is no list of supported apps.

- **A recently paused, seekable local session** can release its output when
  asked to seek. The helper seeks back up to two seconds, waits 100 ms and
  requests the original position only if the source is still paused. A
  started player under the source app's UID cancels that return seek.
  Stremio 1.14.1 supported this during the TrueHD/Atmos test. The player
  may briefly rebuffer or round to a keyframe.
  If you return during the seek, playback may resume up to two seconds earlier.
- **A player without an active media session** can still hold HDMI. Plex
  2026.24.0 did this with Dolby Digital Plus. The helper opens its own 5.1
  PCM track, writes about 171 ms of silence at 48 kHz and releases it.
  This uses the box’s direct PCM output, which can let ordinary stereo audio
  through. The helper also uses this method when a paused session cannot
  seek safely. It never stops the original player or changes your sound mode.

A seek requires a known duration, a position at least one second from either
end and a pause timestamp at most 15 seconds old. If two further checks still
show an encoded HDMI signal, the same inactive client and session, and the
original pause timestamp is still valid, the helper can try silent PCM once.
The transmitter can use either SPDIF or I2S internally. The module checks
which one is feeding HDMI before reading its format. The unused selector can
show stereo throughout a Dolby movie.

### When recovery runs

Home recovery is enabled by default for the Android owner profile. On an
app change, the listener first looks for an awake HDMI bitstream on a direct
or offload output. It waits 750 ms before checking for a paused track and
another 250 ms to confirm a match. For slower players it backs off to two
seconds between checks, with at most seven attempts to find a stable track.
The helper starts after two matching observations so a slow pause cannot
use up its timeout. If Android still shows a playing session after the track
pauses, the helper checks again up to twice at 250 ms intervals.

Before the first request and again before a post-seek fallback, the listener
checks Passthrough on both sides of the last AudioFlinger dump. A switch to
PCM, a failed read, a changed track or an active destination bitstream cancels
recovery. A cancelled initial check leaves the track eligible for a later
attempt.

The helper checks the paused track and its owner again before acting. A
second app can keep mixing HDMI stereo if its process and audio session
match an active PCM mixer track in the final dump.

Android can keep reporting a VLC track as playing after you exit the video.
The listener checks the track, process, session and port at the app switch
and again just before recovery. It ignores that track only if both readings
show the same disabled, inactive HDMI PCM track with zero frames played
or queued and silent gain. This works across players without closing an
app or stopping its audio. A new or unrecognized player cancels recovery.
The helper receives these identifiers through a private pipe and discards
them on exit.

Recovery skips active playback by the source, picture-in-picture, conflicting outputs,
ambiguous owners and remote sessions. A return to the original app cancels
pending recovery. The helper sends no global media keys and never sends Play.

The log omits app names, media titles and playback positions. A 30-second
cooldown limits repeat attempts for the same pause. It stores uptime and
a digest of the process, session, port and, when available, AudioFlinger's
server frame counter. A changed counter lets a new pause on the same track
qualify without waiting 30 seconds. Rebooting clears the file. Android player
APIs, firmware and receiver behavior can vary. If switching leaves audio
silent, exit the original video with Back. See [device tests and limitations](stremio-resume.md).

**Stremio with VLC** can hold an IEC 61937 stream open even after the silent
track plays. It also failed to recreate its video surface on one Home test.
If there is sound but the screen is black, back out and reopen the video.
Use Stremio’s ExoPlayer when the title supports it. The module cannot
recreate another app’s video decoder.

To disable the listener's seek and silent PCM actions, run the following
from a connected computer. The two-output policy stays in effect. Remove
the marker to turn the listener back on and allow a monitor interval for
restart before switching from a player to Home again.

```sh
adb shell "su -c 'touch /data/adb/onn_lossless/disable_home_recovery'"
```

### Checking a device

1. Play a TrueHD/Atmos or DD+ Atmos clip. Check the receiver format. Press
   Home during playback and wait about ten seconds. Try navigation sounds
   and stereo audio in a second app. Repeat with a quick jump from Home to
   a second app. Return to the same clip and press Play. Check sync and
   the receiver format.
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
restore record across outages and reboots. It can finish the restore during
the toggle cooldown. If the restore fails, it waits about a minute between
attempts. After three failed writes it keeps the record and stops writing,
even across HAL restarts. **Action** shows the pending state and can retry.
Selecting PCM, Manual or Always cancels a pending restore to Passthrough.
If either write is already queued, the module remembers the latest choice
within the same 90-second window. It reapplies that choice only if the
queued write lands. To choose Automatic intentionally, wait for the pending
indicator to clear. While a refresh is pending, Automatic looks like the
module's temporary selection.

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
- **Fragmented DTS input** uses a 32 KiB buffer with 15 extra bytes for
  up to three alignment zeros and a 12-byte header. A partial sync or
  header after those zeros can span calls, including after a seek.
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
attempts. It restores the original mode from Passthrough or an interrupted
refresh. A newer choice recorded during a refresh takes priority if the
queued write landed. A new install or a different selected mode cancels
the restore. Disabling alone does not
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

[GitHub Actions](../.github/workflows/tests.yml) runs these on pull requests
and on every push to `main`.

The runtime tests run entirely in a temporary directory with simulated Android
commands. Run an individual group by appending `policy`, `handoff`, `players`,
`hal` or `boot` to `busybox ash tests/test_runtime.sh`. Each group has its
own fixture directory. The Python tests also check generated XML with an
independent parser and reject ZIPs missing required installer files.
The C test uses the host compiler and sanitizers, including a
sweep of 50,048 split positions and small seek prefixes with 1–16 bytes
left in the old frame in both byte orders. Additional cases split padded
16-bit and 14-bit headers and check payloads ending in zeros. The Java test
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

## Publishing an update

Magisk reads [update.json](../update.json) from `main`. Change it last, because
users are offered the update as soon as it lands there.

1. Raise `version` and `versionCode` in `module/module.prop`, update the version
   check in `tests/test_package.py` and add a `CHANGELOG.md` entry.
2. Build the ZIP and publish it in a GitHub release tagged with that version.
3. Set `version`, `versionCode` and `zipUrl` in `update.json`, then push to `main`.
