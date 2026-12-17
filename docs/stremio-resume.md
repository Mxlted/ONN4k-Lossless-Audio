# Keeping a Stremio title open after Home

The v2.4 release uses the same audio code and settings as the v2.13-test
build tested on the US onn 4K Pro. Only the version and version code
changed in the Magisk ZIP. The test labels below identify the builds
used for each measurement.

## Faster switching in v2.4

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
The installed version keeps the [guarded fallback](playback-and-recovery.md#audio-after-pressing-home).
After installation and reboot, the viewer used the remote to switch from
Stremio through Home to SmartTube and back. HDMI changed to PCM in **2.79 s**
from the Home event. The listener did not send Stop. Stremio resumed with
7.1 TrueHD at 48 kHz, and the viewer confirmed Atmos. Timing can vary with
the stream, device load and receiver.

## Initial tests with v2.12-test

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
