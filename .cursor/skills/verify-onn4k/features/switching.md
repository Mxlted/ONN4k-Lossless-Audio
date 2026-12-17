# Switch apps and resume playback

A viewer leaves a player running a Dolby or DTS soundtrack, hears stereo audio in another app, then returns and resumes the same title with picture and its original soundtrack.

## Sub-features

- `switch-home` releases a paused bitstream after Home.
- `switch-quick` covers an immediate stereo launch after Home.
- `switch-direct` covers jumping between apps without Home.
- `switch-encoded` covers a Plex DD+ to Stremio TrueHD round trip and a second pause inside the cooldown.
- `switch-resume` restores the original format on a normal Play.
- `switch-empty` covers a previous player still marked as started after Back.
- `switch-exclusions` checks Back, foreground pause, rapid return, PiP, background playback and PCM.

## How to get to it (user POV)

Start a title in **Stremio → ExoPlayer** or **Plex**. Press **Home** on the remote, open **SmartTube** and start stereo playback. Also use an available direct app shortcut without visiting Home. Return to the original player and press **Play**.

## Driving it with the remote and ADB

**Preconditions**

Use the Android owner profile. Require [confirmed playback](formats.md), `Home opt-out: no` and a live Home listener. Have a seekable local TrueHD/Atmos title in Stremio, a Plex DD+ title, a DTS-HD clip and an audible stereo clip. Start well away from either end. Record the starting position privately. Use separate runs or distinct step names for each player and route.

- **Establish the source.** Run `Save-OnnDiagnosis source-playing` while audio is audible. Capture the receiver input and active HDMI path. Use the remote to leave during playback without first pressing Stop.
- **Home only.** Press **Home** or run `& $adb -s $serial shell input keyevent KEYCODE_HOME` and run `Save-OnnDiagnosis home-early`. After about ten seconds run `Save-OnnDiagnosis home-settled`. Review `Home without PiP`, paused matches, `Last Home check`, new log lines and the transmitter. Confirm stereo navigation sound where enabled, then play a stereo clip in SmartTube. Run `Save-OnnDiagnosis home-stereo` and confirm audible PCM.
- **Quick launch.** Start again from verified encoded playback. Press **Home** and immediately launch SmartTube. Do not wait for a diagnosis between actions. Run `Save-OnnDiagnosis quick-stereo` during the stereo clip. Require audible audio and PCM on HDMI.
- **Empty track.** In standalone VLC, play a local 5.1 clip, exit with Back and repeat with a stereo clip. Check `dumpsys audio` for a started VLC AudioTrack and `dumpsys media.audio_flinger` for its disabled, inactive PCM track with zero frames played or queued. If present, leave VLC in the background and repeat the Plex → Home → SmartTube → Plex test. Confirm the same empty track survived the switch, the listener reported a new recovery and both videos were audible. See the [device observations](../../../../docs/stremio-resume.md#empty-vlc-track-after-back).
- **Direct switch.** From verified playback use a direct app shortcut to a stereo player. Record the actual shortcut and destination. Run `Save-OnnDiagnosis direct-stereo`. Require the same audible PCM result. A Home transition does not cover this path.
- **Return after each route.** Stop the stereo clip, return to the first player and press **Play** once. Run `Save-OnnDiagnosis resumed`. Require a picture, sync, audible sound, the original receiver format and a nearby playback position. Repeat the routes with the other player and DTS-HD.
- **Switch between encoded players.** Play Plex DD+ and capture `Save-OnnDiagnosis plex-ddp`. Leave it paused in the background, switch to Stremio and start TrueHD/Atmos. Capture `Save-OnnDiagnosis stremio-truehd`. Return directly to Plex and resume DD+ with one press of Play. Capture `Save-OnnDiagnosis plex-resumed`. Check audible, synchronized playback, picture and the matching receiver format at each step. When a destination is already playing encoded audio, require continuous encoded output and no recovery seek or silent PCM injection over it.
- **Pause again within 30 seconds.** Let Plex advance on the same track, then leave it again before 30 seconds have elapsed since the first pause. Record the interval, verify that the playback position advanced and capture `Save-OnnDiagnosis plex-second-pause`. A changed playback head should allow the new pause to qualify. Repeated activity events for the unchanged pause must still be suppressed. Resume Stremio and verify uninterrupted TrueHD when already active, then return and confirm audible Plex DD+ again.
- **Check exclusions separately.** Pause in the foreground, return immediately after Home, try PiP and genuine background playback, leave normally with **Back**, then repeat with PCM. Capture `Save-OnnDiagnosis exclusion-before` and `Save-OnnDiagnosis exclusion-after` per case with distinct suffixes. Verify there is no unwanted seek, stop, auto-play, mode change or new recovery attempt for an ineligible track.

## Gotchas

- A player may release audio on its own. That proves the audible transition only. To credit recovery, require a matching fresh decision and HDMI transition. A previous `Last Home check` can persist. Inspect the selected HDMI source because the unused I2S input can show PCM during SPDIF playback.
- Except for the second-pause test, allow 30 seconds between attempts on the same track. A seekable paused session can briefly move back up to two seconds. A player without a session may use silent PCM. The result must still be audible stereo followed by normal resume.
- Stremio's VLC backend can retain the bitstream or lose picture. Record failure before reopening the title with Back. An unavailable direct shortcut, missing second app or disabled listener is a failed precondition for the affected path. See the [player observations](../../../../docs/stremio-resume.md).
