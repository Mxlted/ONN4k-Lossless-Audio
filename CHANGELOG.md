# Changelog

## v2.4.3
- Patch a copy of the box's own audio HAL at each boot instead of shipping
  two patched vendor files. The result is byte-for-byte the same HAL as in
  v2.4.2, so playback is unchanged. The ZIP drops from 1.3 MB to about 53 KB.
- Check for updates from the Modules tab in Magisk. Flash this version by
  hand to get later ones there. Magisk version code 25.

## v2.4.2
- Restore stereo after leaving a Dolby or DTS player even when Android
  still lists an empty VLC track as playing. Magisk version code 24.
- Recheck the output mode and active players before a recovery seek or
  silent PCM playback. A new bitstream takes priority.
- Handle more DTS frame boundaries after seeking and when a header
  arrives in separate buffers.
- Keep newer sound mode selections when a delayed audio service request
  completes. Cancel startup cleanly if Magisk disables the module.

## v2.4.1
- Fix a paused player reclaiming HDMI and causing the other player to
  lose passthrough or fall back to PCM. Magisk version code 20.
- Allow two players to keep their passthrough outputs open, with one
  active at a time on each supported output profile.
- When two players are paused, check the app you just left. Wait for a
  slow pause and skip recovery if the other player has started its bitstream.
- Allow a quick second handoff when playback has advanced on the same track.

## v2.4
- Release HDMI for stereo audio when switching away from a paused player.
  Use the player’s seek controls when available or a short silent PCM track
  when the app closes its media session. Check both HDMI audio paths.
- This revision of v2.4 uses Magisk version code 17. Flash it over the
  original v2.4 (code 16) to get the app-independent fix.
- Handle split and combined DTS frames and cap output bursts at 32 KiB.
- Preserve the selected output mode across reboots, check audio services
  and mounts at startup, and recover Passthrough after an audio HAL reset.

## v2.3
- **7.1 DTS-HD MA and DTS:X now bitstream in ExoPlayer apps** (Nuvio, Just
  Player, …). Before, those apps decoded 7.1 DTS tracks to 7.1 PCM in software,
  while 5.1 tracks and other players (Stremio, Kodi) were fine. Cause: MKV DTS
  tracks are read as plain DTS, and the box only advertised plain DTS up to 5.1.
  The module now adds a 7.1 DTS profile to the audio policy. No binary changes.
- Tested in Nuvio on the Canadian unit: Ex Machina (DTS:X 7.1) shows DTS:X on the
  receiver; TrueHD 7.1 Atmos and DTS-HD MA 5.1 still bitstream as before.

## v2.2
- DTS burst timing is now read from each frame's core header. **44.1 kHz DTS**
  (previously silent) plays; 48 kHz DTS core and DTS-HD MA unchanged.

## v2.1
- **Real DTS-HD MA / DTS:X lossless** over HDMI high-bit-rate: replacement DTS
  decoder that builds IEC 61937-5 type IV bursts, plus three boot-time patches to
  `libamladecs.so`. (v2.0 only sent the DTS core.)
- **TrueHD fixed**: the HAL now runs in real Passthrough mode, so TrueHD goes out
  as TrueHD instead of being decoded and re-wrapped as MAT PCM.
- US firmware support (separate patched HAL, picked by SHA-256 at boot).

## v2.0
- DTS-HD MA / DTS:X support alongside TrueHD: HAL patches so Android sees DTS-HD,
  DTS/DTS-HD profiles in the audio policy, Passthrough audio config.

## v1.0
- TrueHD / Atmos passthrough.
