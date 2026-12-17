# onn 4K Pro — Full Lossless Audio Passthrough

### [Download onn-lossless-passthrough-v2.4.2.zip](https://github.com/Mxlted/ONN4k-Lossless-Audio/releases/download/v2.4.2/onn-lossless-passthrough-v2.4.2.zip)

[Install](#install) · [Release notes](https://github.com/Mxlted/ONN4k-Lossless-Audio/releases/tag/v2.4.2) · [Setup and troubleshooting](docs/playback-and-recovery.md)

**Switch between two passthrough players without losing Atmos.** Press
**Home** during playback, start a title in the other app, then return to
the first player and press **Play**. On the US onn 4K Pro we verified
[Plex Dolby Digital Plus → Stremio TrueHD → Plex Dolby Digital Plus](docs/stremio-resume.md#switching-from-plex-to-stremio).
The module also handles stereo apps such as SmartTube and checks direct
app switches. Recovery uses the paused track and player controls in any app.

**v2.4.2 restores stereo after leaving Plex even if VLC left an empty
track in the background.** Android can report that track as playing.
The listener now checks whether it ever received audio.

Stremio’s built-in VLC player can still hold its own bitstream open or return
with a black screen. Use ExoPlayer when available, or back out and reopen
the title. See [how recovery works](docs/playback-and-recovery.md#audio-after-pressing-home).

This fork builds on [kushmint’s v2.3](https://github.com/kushmint/ONN4k-Lossless-Audio/releases/tag/v2.3),
including 7.1 DTS-HD MA and DTS:X passthrough in ExoPlayer apps such as Nuvio
and Just Player.

---

This Magisk module enables **Dolby TrueHD/Atmos** and **DTS-HD Master Audio/DTS:X**
passthrough over HDMI on the **2026 onn 4K Pro (S905X5M)**. You need a
[supported firmware build](#tested-on), a player that supports passthrough
and a receiver or soundbar that can decode the format.

## What you get

- **Lossless audio** — send the original TrueHD or DTS-HD stream to your receiver.
- **Automatic setup** — the module selects Passthrough on first install and
  keeps your output preference across reboots.
- **Reversible changes** — the system partitions stay untouched. Disable the
  module and reboot to unload the patches.
- **Bonus unlocks** — Dolby DRC, DTS DRC, and other hidden audio settings that
  onn left in the firmware but hid from the UI

## Supported formats

| Format | Stock onn behavior | With this module |
|---|---|---|
| Dolby TrueHD | Re-encoded to DD+ | Lossless passthrough |
| Dolby Atmos (TrueHD) | Re-encoded to DD+ | Lossless passthrough |
| DTS-HD Master Audio | Downgraded to DTS core | **Lossless passthrough** |
| DTS:X | Downgraded to DTS core | **Lossless passthrough** (7.1 in ExoPlayer apps since v2.3) |
| Dolby Digital / DD+ | Passthrough | Passthrough (checked) |
| DTS core only (48 kHz and 44.1 kHz) | Passthrough | Passthrough (checked, v2.2) |

## Tested on

[Upstream](https://github.com/kushmint/ONN4k-Lossless-Audio/tree/v2.3) tested
passthrough on the two firmware builds below. The [app switching tests](docs/stremio-resume.md)
used the US unit with Plex 2026.24.0, Stremio 1.14.1 and SmartTube.

| | Canadian unit | US unit |
|---|---|---|
| Device | onn 4K Pro Streaming Device (2026), `jarvis2` | same |
| Product | `jarvis2_row` | `jarvis2` |
| Chip | Amlogic S905X5M | same |
| Android | Android TV 14 (API 34) | same |
| Firmware | `URO3.260203.009.A2.15016191` (built 2026-03-12) | `URO3.260203.035.A1.15640252` (built 2026-06-15) |
| Security patch | 2026-02-01 | 2026-06-01 |
| Kernel | `5.15.196-android14-11-g3d26c188ef7e-ab14657224` | same |
| Magisk | 30.7 | 30.7 |

The kernel is the same on both, but the firmware builds differ, and so do their
audio HALs (`audio.primary.amlogic.so`), so a single patched binary can't serve
both.

### HAL version check

The module ships a patched HAL for each build and, at every boot, hashes the
device's stock HAL (SHA-256) and picks the matching one. **If the hash matches
neither known build, the module installs nothing and changes nothing** (it fails
closed), so it can't break an unrecognised firmware. The `libamladecs.so`
patches are likewise byte-verified before being applied and skipped on any
mismatch.

| Unit | Firmware | Audio HAL (stock sha256) | Status |
|---|---|---|---|
| Canadian | `URO3.260203.009.A2.15016191` | `139a5fd5…` | Fully tested: DTS-HD MA, DTS:X, TrueHD, DD+ |
| US | `URO3.260203.035.A1.15640252` | `bc26b0cd…` | Fully tested: DTS-HD MA, DTS:X, TrueHD, DD+ |

If you get it working on another firmware, open an issue.

## Install

If you have the older **TrueHD/Atmos Passthrough** module installed, disable it
and reboot first. Existing **Lossless Audio Passthrough** installs update in place.

1. Make sure your onn 4K Pro is rooted with Magisk. See the [upstream root guide](https://github.com/kushmint/onn-4k-pro-2026-unlock-root).
2. Flash [onn-lossless-passthrough-v2.4.2.zip](https://github.com/Mxlted/ONN4k-Lossless-Audio/releases/download/v2.4.2/onn-lossless-passthrough-v2.4.2.zip) in Magisk and reboot.
3. Allow about a minute for the audio services to restart. Audio cuts out briefly.
4. Fresh installs select **Passthrough**. Upgrades keep your output mode.
   Use **Action** in Magisk to check or change it.

Play a movie with a TrueHD Atmos or DTS-HD MA soundtrack and check your
receiver — it should show the full lossless format instead of PCM or a lossy
re-encode. Use a player that sends the bitstream out (Nova, Kodi, VLC,
Syncler/ExoPlayer all do).

To build the ZIP yourself, run `python3 build-zip.py`.

## How it works

Nothing on the system is permanently modified. Everything happens in memory
after boot and is gone on the next reboot if the module is off.

### Real Passthrough mode

The HAL has an internal digital-audio mode: Auto (4) or Bypass (6). In Auto,
Dolby's MS12 engine **decodes TrueHD to 8-channel PCM and re-wraps it as MAT 2.0
(PCM)** — your receiver shows "Dolby Surround PCM". The TrueHD bypass
(`dolby_truehd_bypass_process` → MAT encoder → HDMI) is keyed to Bypass mode in
a dozen places. With **Passthrough (Bypass)** selected, the receiver gets
the original TrueHD/Atmos bitstream.

### TrueHD / Atmos

- The HDMI audio link was capped at 96 kHz. TrueHD needs 192 kHz. A small
  kernel module (`t9015rate.ko`) raises that limit in memory.
- The firmware has a TrueHD passthrough switch
  (`ro.vendor.platform.is.aml_truehd_passthrough`), just turned off. The module
  flips it on and disables the "force DD+" flag.
- `AUDIO_FORMAT_DOLBY_TRUEHD` is added to the audio policy surround format list.

### DTS-HD MA / DTS:X

Four pieces, all applied in memory at boot:

**1. Make Android see DTS-HD (two patches to `audio.primary.amlogic.so`).**
The stock HAL *detects* DTS-HD from the receiver's EDID — then hides it.

- `hdmi_encodings` handler (34 bytes): replaces dead logging code with a
  DTS-HD capability check that appends `"dtshd;"` to the response, so the
  DroidLogic framework knows DTS-HD is available.
- `sup_formats` gate (2-byte NOP): removes the check that stopped DTS-HD being
  reported to AudioPolicyManager, so a full DTS-HD profile appears on HDMI Out.

The module also adds `AUDIO_FORMAT_DTS_HD` / `AUDIO_FORMAT_DTS` profiles to the
audio policy XML (`compress offload`, `ms12 direct`, and the HDMI Out device
port) so apps see them in `AudioDeviceInfo.getEncodings()`.

Both mixPorts also get a static **7.1 `AUDIO_FORMAT_DTS`** profile (v2.3). The HAL's
own DTS profile stops at 5.1, and ExoPlayer/Media3 apps (Nuvio, Just Player, ...)
read MKV DTS-HD MA / DTS:X tracks as plain DTS and check their channel count
against the mixPort profiles. Before v2.3, 7.1 DTS-HD MA and DTS:X tracks were
refused passthrough in those apps and decoded to 7.1 PCM; 5.1 tracks were fine.

**2. Send the *whole* DTS-HD stream, not just the core.** The stock DTS
"decoder" (`libHwAudio_dtshd.so`, SoftDCA) only strips the DTS core
(~1.5 Mbps) out of a DTS-HD MA stream and frames it. The module mounts a
replacement (`src/dtshd/dtshd_passthrough.c`) that follows the stock library's
ABI — recovered by disassembly — and instead builds an **IEC 61937-5 type IV
(DTS-HD) HBR burst** around the complete core+extension access unit:
`F872 4E1F | Pc | Pd | 01 00 … FE FE | length | DTS data`. The burst timing is
read from each frame's DTS core header: a 512-sample 48 kHz frame (what nearly
every film uses) is padded to 32768 bytes on a 192 kHz × 8 ch link (`Pc=0x0411`);
44.1 kHz streams run the link at 176.4 kHz instead, and 256-sample frames use a
half-length burst. (v2.1 hardcoded the 48 kHz timing, so 44.1 kHz DTS was silent.)

**3. Tell the HAL it's a DTS-HD HBR stream (three patches to `libamladecs.so`).**
The Amlogic decoder wrapper hard-codes the passthrough stream as plain DTS,
stereo, 48 kHz. Three byte-verified patches, made **at boot to your device's own
copy** (and skipped if the bytes aren't what's expected):

- inner format `DTS` → `DTS_HD`
- channel count `2` → `8` (this is what routes it to the HDMI HBR device)
- remove the 48 kHz sample-rate clamp so 192 kHz reaches the HAL

**4. HDMI side.** The HAL opens the HBR device (192 kHz × 8 ch), the kernel
HDMI transmitter is told `CT_DTS_HD`, and the receiver locks to DTS-HD MA.

### Regenerating the pieces

```
# audio.primary.amlogic.so (the HAL): 2 patches, step 1 above
python3 patch_hal.py <stock-CA-HAL> <out>      # Canadian HAL
python3 patch_hal_us.py <stock-US-HAL> <out>   # US HAL

# libamladecs.so (decoder wrapper): 3 patches, step 3 above
python3 src/dtshd/patch_amladecs.py <in> <out> # same patches the module makes at boot

# replacement DTS decoder, step 2 above
sh src/dtshd/build.sh                          # needs clang
```

Every script verifies the expected bytes at each patch site before writing, so
it won't silently produce a broken binary on the wrong input. The full
reverse-engineering notes are in [`src/dtshd/NOTES.md`](src/dtshd/NOTES.md).

## Other settings it unlocks

The module also enables hidden audio options that onn left in the firmware:

- **Dolby DRC Mode** (Line / RF) — dynamic range compression for late-night
  listening
- **DTS DRC Mode** (on / off) — same for DTS content
- **Dialog Enhancer** and **Downmix Mode** — were already there, just had no
  menu path

## Known limitations

- **DTS core-only tracks** (plain DTS 5.1, no HD extension) are sent as a DTS-HD
  burst by the replacement decoder; receivers show them as plain DTS. Checked at
  48 kHz and 44.1 kHz in Just Player (ExoPlayer) and Kodi. DTS streams with
  1024-sample frames (rare) still use the 48 kHz/512 timing — if a plain-DTS file
  breaks up for you, please open an issue with the player name and the file's
  MediaInfo.
- **"Dolby Atmos" instead of "Dolby TrueHD" on Samsung soundbars.** Over HDMI,
  TrueHD always travels inside a MAT container. Samsung bars (Q990 series) show any
  TrueHD Atmos stream as "Dolby Atmos", so this alone doesn't mean it was decoded.
  v2.0 really did decode TrueHD to PCM-in-MAT (Auto mode); since v2.1 the HAL runs
  in Passthrough and sends the original TrueHD. An AVR that shows the input format
  will show Dolby TrueHD / Atmos.
- **Multichannel AAC in VLC is silent** (the amp shows multichannel PCM, no sound).
  That also happens with the module disabled — VLC never writes audio to the 5.1/7.1
  output on this box. Just Player, Nova and Kodi play the same files fine.
- **96 kHz TrueHD** (rare — mostly music and test files) plays as stereo PCM.
  That's Dolby's own code on the box. 48 kHz TrueHD, which is what movies use,
  works fine.
- **System sounds are silent during lossless playback.** HDMI carries an
  encoded stream while passthrough is active. A paused player can keep the
  link open after Home. See [Home recovery](docs/playback-and-recovery.md#audio-after-pressing-home).
- The module keeps your selected output mode. If the audio HAL resets to
  Auto while Passthrough is selected, [HAL recovery](docs/playback-and-recovery.md#hal-recovery)
  can reapply it.

## Changelog

### v2.4.2
- Restore stereo after leaving a Dolby or DTS player even when Android
  still lists an empty VLC track as playing. Magisk version code 24.
- Recheck the output mode and active players before a recovery seek or
  silent PCM playback. A new bitstream takes priority.
- Handle more DTS frame boundaries after seeking and when a header
  arrives in separate buffers.
- Keep newer sound mode selections when a delayed audio service request
  completes. Cancel startup cleanly if Magisk disables the module.

### v2.4.1
- Fix a paused player reclaiming HDMI and causing the other player to
  lose passthrough or fall back to PCM. Magisk version code 20.
- Allow two players to keep their passthrough outputs open, with one
  active at a time on each supported output profile.
- When two players are paused, check the app you just left. Wait for a
  slow pause and skip recovery if the other player has started its bitstream.
- Allow a quick second handoff when playback has advanced on the same track.

### v2.4
- Release HDMI for stereo audio when switching away from a paused player.
  Use the player’s seek controls when available or a short silent PCM track
  when the app closes its media session. Check both HDMI audio paths.
- This revision of v2.4 uses Magisk version code 17. Flash it over the
  original v2.4 (code 16) to get the app-independent fix.
- Handle split and combined DTS frames and cap output bursts at 32 KiB.
- Preserve the selected output mode across reboots, check audio services
  and mounts at startup, and recover Passthrough after an audio HAL reset.

### v2.3
- **7.1 DTS-HD MA and DTS:X now bitstream in ExoPlayer apps** (Nuvio, Just
  Player, …). Before, those apps decoded 7.1 DTS tracks to 7.1 PCM in software,
  while 5.1 tracks and other players (Stremio, Kodi) were fine. Cause: MKV DTS
  tracks are read as plain DTS, and the box only advertised plain DTS up to 5.1.
  The module now adds a 7.1 DTS profile to the audio policy. No binary changes.
- Tested in Nuvio on the Canadian unit: Ex Machina (DTS:X 7.1) shows DTS:X on the
  receiver; TrueHD 7.1 Atmos and DTS-HD MA 5.1 still bitstream as before.

### v2.2
- DTS burst timing is now read from each frame's core header. **44.1 kHz DTS**
  (previously silent) plays; 48 kHz DTS core and DTS-HD MA unchanged.

### v2.1
- **Real DTS-HD MA / DTS:X lossless** over HDMI high-bit-rate: replacement DTS
  decoder that builds IEC 61937-5 type IV bursts, plus three boot-time patches to
  `libamladecs.so`. (v2.0 only sent the DTS core.)
- **TrueHD fixed**: the HAL now runs in real Passthrough mode, so TrueHD goes out
  as TrueHD instead of being decoded and re-wrapped as MAT PCM.
- US firmware support (separate patched HAL, picked by SHA-256 at boot).

### v2.0
- DTS-HD MA / DTS:X support alongside TrueHD: HAL patches so Android sees DTS-HD,
  DTS/DTS-HD profiles in the audio policy, Passthrough audio config.

### v1.0
- TrueHD / Atmos passthrough.

## Removing it

Disable or remove the module in Magisk and reboot. If Magisk is unavailable,
see [how to disable this module over ADB](docs/playback-and-recovery.md#removing-it).

## Source

- `module/` — the Magisk module
- `module/hal/` — the patched audio HALs (Canadian and US) and the replacement DTS decoder
- `module/common/mode.sh` — output selection and recovery after delayed DroidAudio writes
- `module/common/dtshd.sh` — boot-time patching/mounting of the DTS-HD pieces
- `patch_hal.py`, `patch_hal_us.py` — reproduce the patched HALs from the stock binaries
- `src/dtshd/` — replacement DTS decoder source, wrapper patcher, and reverse-engineering notes
- `src/recovery/` — Android helper for paused media sessions and silent PCM
- `src/kernel/` — the 192 kHz kernel helper and how to build it
- `src/overlay/` — the Settings overlay and its build script

## Credits

- [Spark-NV](https://github.com/Spark-NV) for the original TrueHD passthrough
  module, kernel helper, and Settings overlay
- DTS-HD MA / DTS:X lossless passthrough, the TrueHD bypass fix, and US-unit
  support by [kushmint](https://github.com/kushmint)
- [volturra](https://github.com/volturra/ONN4k-Lossless-Audio/tree/81ca10f20e110dd80cbdc611f13e3e91464007ba)
  for decoder, test and recovery work this fork builds on
- [Mxlted](https://github.com/Mxlted/ONN4k-Lossless-Audio) for Stremio audio
  switching, Atmos resume and the v2.4 integration

The kernel helper is GPL-2.0.
