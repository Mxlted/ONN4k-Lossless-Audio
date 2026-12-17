# HDMI audio when switching players

The original v2.4 ZIP (Magisk code 16) used a seek only for Stremio. The
revised ZIP (code 17) checks player capabilities and the paused HDMI track
for all apps. It supports Home and direct app changes. The [recovery guide](playback-and-recovery.md#audio-after-pressing-home)
describes the current behavior and opt-out.

## Empty VLC track after Back

On the US onn 4K Pro, standalone VLC 3.7.2 Beta 3 left a track behind
after playing a local test clip and exiting with Back. Android reported
the track as started. AudioFlinger showed a disabled PCM track with no
frames played or queued. On v2.4.2 test code 23, pressing Home during a
subsequent Plex movie produced `Skipped (new playback)` and HDMI stayed
on Dolby Digital Plus.

With v2.4.2 code 24 installed, we reproduced the empty track and left
VLC running in the background for the entire test.

| Remote action | HDMI and player state |
| --- | --- |
| Start Plex | Dolby Digital Plus with Atmos |
| Press Home during playback | Stereo PCM after about four seconds. Plex kept its paused track. |
| Play a SmartTube video | Audible 48 kHz stereo with picture |
| Return to Plex and press Play | Dolby Digital Plus on the same audio session. Picture and Atmos were in sync. |
| Switch to Stremio ExoPlayer | 7.1 TrueHD at 48 kHz with picture and Atmos |
| Press Home during TrueHD playback | Stereo PCM after about five seconds |

The listener logged `Silent track, HDMI reports PCM` after leaving Plex
and `Seek requested, HDMI reports PCM` after leaving Stremio.
The empty VLC track kept the same track ID, process, session and port.
The [recovery checks](playback-and-recovery.md#audio-after-pressing-home)
only ignore it while it stays inactive and empty.

VLC itself can still fail to send audio. It logged a `DynamicsProcessing`
error when opening a 5.1 PCM output for a TrueHD clip. With software-decoded
test video, VLC sent stereo samples but the 5.1 track again stayed empty.
In a separate test with that empty direct track present, a test client
played and paused Dolby Digital. Running the recovery check returned
HDMI to stereo while the Dolby track stayed paused.

## Switching from Plex to Stremio

On the US box with v2.4 code 17, pressing Home during Plex DD+ Atmos
playback returned HDMI to stereo. Plex kept its paused E-AC-3 JOC track.
Stremio opened a 48 kHz TrueHD output. About 840 ms later, Plex reopened
its offload output on a new port. Stremio logged an AudioTrack write
failure (`-6`) and switched to PCM. Both titles were audible in this run.
Hearing the second player did not establish that it kept Atmos.

Android's [direct output selection](https://github.com/LineageOS/android_frameworks_av/blob/lineage-21.0/services/audiopolicy/managerdefault/AudioPolicyManager.cpp#L1391-L1430)
can reclaim an existing output when a profile has reached its open limit.
The [profile limits](https://github.com/LineageOS/android_frameworks_av/blob/lineage-21.0/services/audiopolicy/common/managerdefinitions/include/IOProfile.h#L192-L223)
distinguish open outputs from active ones. Version 2.4.1 sets
`maxOpenCount="2"` and `maxActiveCount="1"` on the two non-tunneled
passthrough profiles. It uses the same HAL and decoder as v2.4.

With code 18 installed on the US box, Android reported two separate
`compress offload` outputs. Plex stayed paused on its original port while
Stremio played 48 kHz TrueHD. Both tracks appeared paused on Home and
the listener released Stremio's output. Playback then followed this sequence.

| Remote action | Selected HDMI signal |
| --- | --- |
| Start Plex | Dolby Digital Plus |
| Home, then start Stremio | Dolby TrueHD |
| Home, then resume Plex | Dolby Digital Plus |
| Home, then resume Stremio | Dolby TrueHD on the same audio session |
| Home, then play SmartTube | Stereo PCM |
| Home, then return to Stremio | Dolby TrueHD on a new audio session |

The viewer confirmed sound in both players and Atmos on return. Stremio
was decoding 4K video at 24 fps after the last switch. These observations
cover the tested titles on one US box. A direct shortcut, the Canadian
firmware and two DTS titles were outside this playback test.

Code 19 also covers a timing case found in simulation. With one old paused
output still open, the departing player can be active or mid-pause at
the first poll. The listener checks the active owner before deciding
whether to keep waiting. It still requires two matching paused samples.
After installing code 19 and rebooting, the same Plex → Stremio → Plex
test again produced DD+ → TrueHD → DD+. The viewer confirmed sound and
Atmos on return. The two outputs stayed separate, and the earlier write
failure did not recur in the captured log.

The public v2.4.1 ZIP (code 20) carries the same files as the tested
code 19 ZIP. Only the version and version code in `module.prop` changed.

For a repeatable test, start away from either end of each title. Use Home
to switch without closing the video. Check DD+ on Plex, TrueHD on Stremio,
then DD+ again after returning to Plex and pressing Play. Repeat on the
same paused titles. Record the selected HDMI input and the active and
paused outputs at each step. A PCM transition on Home is expected. PCM
throughout an encoded title or a second app reclaiming its output while
paused indicates a failed handoff. Check sound, picture, sync and the
receiver's Atmos indicator separately.

## Plex and SmartTube

Plex 2026.24.0 on the US onn 4K Pro removed its Android media session after
Home. Its Dolby Digital Plus track stayed paused on the HDMI offload output.
Stopping that track put it in standby but left the receiver in Dolby.
Android’s I2S selector showed Stereo PCM even during playback because this
stream used the transmitter’s SPDIF input. Both inputs feed the HDMI cable.

A short 5.1 PCM track containing only silence used the direct PCM path and
released the old bitstream. SmartTube played stereo audio while Plex stayed
paused. Returning to Plex and pressing Play restored Dolby Digital Plus.
The viewer confirmed sound in both apps. A separate test that invalidated
offloaded tracks caused Plex to resume in stereo. The module does not use
that approach.

## Stremio and SmartTube

The original Stremio seek tests below used ExoPlayer. In a later trial using
silent PCM alone, HDMI switched to stereo. Android logged a video decoder
reclamation request from SmartTube and Stremio reported a hardware decoder
error. The revised helper prefers the seek for eligible paused sessions.

Stremio’s VLC player used IEC 61937 to carry TrueHD and reported an unknown
duration. Its HDMI output could stay in TrueHD after silent PCM. A separate
experiment that allowed seeking with an unknown duration stalled playback,
so the helper still requires a known duration. On a Home test with recovery
disabled, VLC lost the video surface and the box reported no active video
decoder while TrueHD was playing. Reopening the title restored picture and
sound. These results do not establish support for all players or codecs.

### Independent playback tests

An Android test process on the same box played and paused generated Dolby
Digital silence. With a Home event supplied to the listener and no media
session, HDMI changed to PCM and the original track stayed paused. With
a seekable local session, the same process received seeks to 58 seconds
and back to 60 seconds and released its output. These tests exercised
the two recovery paths independently of Plex and Stremio.

### Faster switching in the original v2.4

The original listener waited two seconds before each of its first two
checks. On the same US onn 4K Pro, the v2.12-test Home event preceded the
HDMI driver's PCM notification by 6.27 seconds. These timings measure
the output format change. A receiver may take additional time to lock on.

The v2.13-test listener starts the Android helper while it checks the
foreground app and HDMI. The helper receives the player IDs only after
two matching samples and the final mode, mount and foreground checks.
If the shell closes the pipe without a match, the helper exits. A return
to Stremio after 0.61 seconds cancelled recovery in a device test.

Checking at 250 ms sometimes caught the launcher between activities.
The first check now waits 750 ms and confirmation waits another 250 ms.
With a 500 ms seek the player sometimes reused the previous output even
after both seek requests. The new helper requests up to two seconds back
and restores the original timestamp 100 ms later when the session is
still paused and out of view.

| Test during development | Home event to HDMI PCM | On return |
| --- | --- | --- |
| Home only, two runs | 1.87 s and 1.96 s | TrueHD both times |
| Immediate SmartTube launch | 3.54 s | TrueHD |
| Immediate SmartTube launch using the packaged helper | 3.08 s | TrueHD |

The tests above withheld the Stop fallback to check the seek in isolation.
The original installed test build kept a guarded Stop fallback. Code 17 replaces it with silent PCM.
After installation and reboot, the viewer used the remote to switch from
Stremio through Home to SmartTube and back. HDMI changed to PCM in **2.79 s**
from the Home event. The listener did not send Stop. Stremio resumed with
7.1 TrueHD at 48 kHz, and the viewer confirmed Atmos. Timing can vary with
the stream, device load and receiver.

### Initial tests with v2.12-test

On the US onn 4K Pro running Android 14, Stremio 1.14.1 resumed a TrueHD
title with Atmos after SmartTube played stereo audio. The first successful
test went through Home. The next test opened SmartTube immediately after
Home. The viewer confirmed audible SmartTube audio and a normal remote
Play with picture and Atmos on return. Two further switches, including a
run of the packaged v2.12-test helper, also showed PCM followed by TrueHD
on HDMI.

After installing v2.12-test and rebooting, the automatic listener handled
a fifth round trip. The viewer controlled both apps with the remote while
ADB observed playback. HDMI switched to PCM about six seconds after Home,
then back to 7.1 TrueHD at 48 kHz on Play. The viewer confirmed SmartTube
audio and Atmos on return. No fallback Stop was sent. These tests used
one device and one title. Live streams, other players and other codecs
were not verified by this test.

## Device observations

| Test | Result on this box |
| --- | --- |
| Leave the paused player alone | SmartTube had an active PCM track while the HDMI transmitter still reported Dolby TrueHD. |
| Stop the Android AudioTrack | The track entered standby and HDMI stayed in TrueHD. |
| Stop the Stremio media session | PCM returned. Normal Play could require reopening the title. |
| Seek back once by 100 or 750 ms | Stremio could resume, but Android reused the same direct output. HDMI stayed in TrueHD. |
| Seek back 500 ms, wait 100 ms, seek to the saved position | The old output closed. SmartTube played PCM. Stremio stayed paused and the new output carried TrueHD on Play. |

In the first successful trace the HAL closed its old output about 63 ms
after the first request, before the return seek. The second request restores
the intended position. The trace does not establish that either delay or
offset will work for every stream. The [Home checks](playback-and-recovery.md#audio-after-pressing-home)
use the physical HDMI format to decide whether a fallback is appropriate.

## Why this approach

The installed TV build identified itself as `com.stremio.one`, version code
`101400001`. Its base APK had SHA-256
`4153838a84429b8d23d300988b0ddfd9d5b1fb2bd986fb91ab15093b4b542ddf`.
Inspection with Android SDK dexdump showed a custom media session and a
`1.11.1-stremio01` Media3 identifier. In this build, the session forwards
Play, Seek and Stop to the player. Its Prepare callback does not forward a
prepare request. The ExoPlayer wrapper's Play path sets the play flag.
These are static observations of this version. Other players can differ.

Upstream Media3 describes [preparing an idle player](https://developer.android.com/reference/androidx/media3/common/Player#prepare()).
Its maintainers also discuss [offloaded tracks remaining open on pause](https://github.com/androidx/media/issues/3493).
For this build, a controller issuing Stop followed by Prepare has no reliable
way to ask the app to load the player again.

In Media3 1.11.1 a [same-position seek can be ignored](https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/ExoPlayerImplInternal.java#L1655-L1676).
A [position reset flushes the audio sink](https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/audio/MediaCodecAudioRenderer.java#L722-L727),
which [can release the audio output](https://github.com/androidx/media/blob/1.11.1/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/audio/DefaultAudioSink.java#L1470-L1490).
Android audio policy can [reuse a matching direct output](https://github.com/LineageOS/android_frameworks_av/blob/lineage-21.0/services/audiopolicy/managerdefault/AudioPolicyManager.cpp#L1391-L1407).
These public sources explain the test design. The vendor firmware and the
Stremio fork may differ from upstream.
