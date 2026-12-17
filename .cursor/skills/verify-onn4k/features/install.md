# Install and check the module

Magisk installs or updates the module. The module description, read-only reports and Action show whether the new build took effect and how to recover from a failed attempt.

## Sub-features

- `install-preflight` checks visible firmware and audio services.
- `install-fresh` defaults to Passthrough on a clean installation.
- `install-upgrade` keeps an existing mode and replaces the installed files.
- `install-check` compares the live installation and mounts to the checkout.
- `install-retry` schedules a retry after a failed apply.
- `install-disable` and `install-remove` cover separate Magisk controls.

## How to get to it (user POV)

Use the [release download or local ZIP](../../../../README.md#install) in Magisk's **Modules** screen. Open **onn 4K Pro Lossless Audio Passthrough** for the description, **Action**, enable switch or removal control. From a computer use the project's ADB verifier or the read-only Action diagnosis.

## Driving it with Magisk and verify_on_device.py

**Preconditions**

Use the [device setup](../SKILL.md#checking-a-real-box) and the exact build to install. Separate fresh and upgrade runs require different starting installations. Only perform a change covered by the device test request. An offline `simulate` run covers installer, lockout, uninstall and ADB probe fixtures.

- **Before flashing.** Run `python -B tools/verify_on_device.py preflight -s $serial -o "$run/preflight.txt"`. Require exit 0, running DroidAudio, a supported HAL and the in-memory policy check. Capture warnings. On a clean unit require the pinned stock HAL and all three stock DTS sites for the full DTS journey.
- **Fresh install.** On a clean supported box use **Modules → Install from storage** and select the ZIP. Record its SHA-256 and installer result. Reboot through Magisk. After audio settles, check for the active module description and Passthrough. Never clear an existing installation to create this precondition.
- **Upgrade.** Start with an earlier Lossless Audio installation. Save its code and selected mode first. Install over it using the same picker, reboot and verify the new code and old selection. For a kept PCM or Automatic selection expect a mode warning. The older **TrueHD/Atmos Passthrough** module must be disabled and the box rebooted first.
- **Verify both CLI views.** Run `python -B tools/verify_on_device.py postflash -s $serial -o "$run/postflash.txt"` and `python -B tools/verify_on_device.py all -s $serial -o "$run/all.txt"`. Check each exit and final line. Require matching installed files and version code, cleared boot guard, live HAL and DTS mounts, supervisor and the expected selection. Run `Save-OnnDiagnosis installed` to compare the visible description with `Live layout valid`, `Audio ready` and `Output mode`.
- **Retry after a real failure.** Only on an enabled, locked-out install with no apply pending, inspect `/data/adb/onn_lossless/apply.log` and run `Save-OnnDiagnosis locked`. Tap **Action** once. Require `Retry scheduled`. Run `Save-OnnDiagnosis scheduled` and check that lockout cleared while audio mode and HAL PID stayed the same. On the authorized reboot repeat postflash with `-o "$run/retry.txt"`. Never induce a broken boot to seed this case.
- **Disable.** Toggle off in Magisk and reboot. Confirm disabled status and a new `preflight` report showing stock files. If the UI is unavailable the [ADB fallback](../../../../docs/playback-and-recovery.md#removing-it) is a separate recovery path. Record which path was actually used.
- **Remove.** On a separate disposable installation with a known original mode, choose removal and reboot. Check that the entry disappears and the previous mode returns if Passthrough remained selected. A later deliberate PCM or Manual choice must survive. Confirm stock files with `python -B tools/verify_on_device.py preflight -s $serial -o "$run/removed.txt"`.

## Gotchas

- Preflight can warn about existing mounts hiding stock files or an unmatched DTS wrapper. A DTS Core fallback fails the full postflash check. Check the actual build against the checkout, even for a downloaded ZIP.
- A retry message only schedules a new boot attempt. An interrupted boot or incomplete rollback can disable the module. Preserve logs and follow the [startup guidance](../../../../docs/playback-and-recovery.md#startup-recovery). Do not clear guards yourself.
- Disabling leaves the module installed and skips the uninstall restore worker. The worker may wait for services and a new installation cancels it. A removed module has no `action.sh` to diagnose.
