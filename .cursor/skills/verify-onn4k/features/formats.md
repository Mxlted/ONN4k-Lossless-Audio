# Play lossless audio over HDMI

A viewer selects a specific movie soundtrack and expects the receiver to decode that format with audible, synchronized playback.

## Sub-features

- `play-truehd` sends 48 kHz Dolby TrueHD with Atmos.
- `play-dtshd` sends DTS-HD Master Audio including the extension.
- `play-dtsx` plays a 7.1 DTS:X track through an ExoPlayer app.
- `play-legacy` preserves ordinary Dolby Digital, DD+ and DTS core playback.

## How to get to it (user POV)

Choose the player, open a known title, select the named audio track and press **Play**. Use Stremio with ExoPlayer for TrueHD, Just Player or Nuvio for 7.1 DTS and Kodi or Just Player for DTS core. Check the receiver's **input** display during playback.

## Driving it with the remote and ADB

**Preconditions**

Require [postflash](install.md), [Passthrough with HAL BYPASS](output.md), a capable HDMI chain and known source tracks. Enable passthrough in the player and check for direct playback without server transcoding. Use media the operator is authorized to play. Record the original player settings.

- **Establish idle state.** Run `Save-OnnDiagnosis playback-idle`. Record the output mode and DTS mounts. The transmitter can show PCM while idle.
- **Play TrueHD.** Select the verified 48 kHz TrueHD/Atmos track in Stremio's ExoPlayer. Run `Save-OnnDiagnosis truehd` while the movie plays. Check for an awake HDMI direct/offload path, the TrueHD signal and receiver input identifying TrueHD/Atmos. Confirm sound, picture and sync.
- **Play DTS-HD MA.** Select a known DTS-HD MA 5.1 track and run `Save-OnnDiagnosis dts-ma`. Require the receiver to identify Master Audio and the live signal to agree. Plain DTS alone fails this track.
- **Play DTS:X.** In Just Player or Nuvio choose the 7.1 DTS:X track, then run `Save-OnnDiagnosis dts-x`. Capture the source's channel count, encoded HDMI output and receiver's DTS:X indication. A fallback to 7.1 PCM fails.
- **Check legacy tracks.** Play Dolby Digital and DD+ with `Save-OnnDiagnosis ac3` and `Save-OnnDiagnosis eac3`. Play DTS core at both 48 and 44.1 kHz with `Save-OnnDiagnosis core48` and `Save-OnnDiagnosis core44`. Check the matching receiver format, stable sound and absence of dropouts on each.
- **Exit.** Use **Back** or `& $adb -s $serial shell input keyevent KEYCODE_BACK` to close playback. Run `Save-OnnDiagnosis playback-end` and verify stereo sound is available again. Restore any player settings changed for this run.

## Gotchas

- Capture the track selection, `Direct/offload`, `HDMI transmitter` and receiver input for each clip. The selected mode or a report of active Android audio alone cannot prove decoding. Missing receiver evidence leaves that assertion unverified.
- A generic Samsung **Dolby Atmos** badge can be ambiguous. Obtain input details or mark the TrueHD distinction unconfirmed. Known 96 kHz TrueHD fallback to stereo PCM makes it unsuitable for the 48 kHz test.
- A DTS core track can travel in an HD burst and still display plain DTS. An HD source that falls back to core is a different outcome. Missing tracks, an incompatible sink or a transcoding source must be reported per ID.
