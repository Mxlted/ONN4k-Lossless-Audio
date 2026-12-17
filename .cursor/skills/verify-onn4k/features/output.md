# Choose the output mode and recover Passthrough

The sound menu selects the output mode, exposes extra audio controls and keeps the user's selection across boots. After an audio service reset, Passthrough should resume when that is the selected mode.

## Sub-features

- `mode-action` opens the vendor sound menu from Magisk.
- `mode-settings` opens it through the TV settings overlay and exposes the additional controls.
- `mode-keep` preserves a deliberate output selection over a reboot.
- `mode-recover` checks automatic HAL recovery and the opt-in restart test.
- `mode-retry` checks manual recovery with Action.

## How to get to it (user POV)

Use **Magisk → Modules → onn 4K Pro Lossless Audio Passthrough → Action** or **Settings → Display & Sound → Audio output mode**. A separate command-line recovery test interrupts system audio.

## Driving it with Magisk, the remote and ADB

**Preconditions**

Require an installed, enabled module and successful postflash. Run `Save-OnnDiagnosis mode-before`. Record the original mode, HAL PID, refresh status and opt-out. Start the normal menu journey with no apply lock or pending refresh.

- **Use Action.** Tap **Action**. Expect `Opened onn's sound menu on the TV.` and the vendor menu. Select **Passthrough**, exit and run `Save-OnnDiagnosis mode-action`. Require `Passthrough (HAL: BYPASS)` and no pending refresh.
- **Use Settings.** Return to the TV settings and select **Audio output mode** with summary **Passthrough, Dolby DRC, DTS DRC**. Confirm the selection from Action. Capture the Dolby DRC Line/RF and DTS DRC on/off choices, Dialog Enhancer and Downmix Mode. Reopen to check any authorized change and restore it. Run `Save-OnnDiagnosis mode-settings` to confirm the output selection.
- **Keep the selection.** Choose **PCM** in the sound menu. Check `Save-OnnDiagnosis pcm-before`, reboot when authorized, wait for startup and run `Save-OnnDiagnosis pcm-after`. The menu and report should still show PCM. Re-select Passthrough and check BYPASS before testing recovery.
- **Confirm automatic recovery.** For an observed HAL restart compare `Save-OnnDiagnosis reset-before` and `Save-OnnDiagnosis reset-after`. Require a changed PID, the same selected mode and BYPASS for Passthrough. Check that no refresh remains. Record an unobserved restart as untested.
- **Request a restart only when explicitly authorized.** Stop playback. Require an enabled HAL monitor, a readable PID and a clean postflash. Run `python -B tools/verify_on_device.py recovery -s $serial --confirm-mutate -o "$run/recovery.txt"` once. Require the restart message, `PASS  New HAL is ready with Passthrough preserved`, exit 0 and `Verification passed.`. Run `Save-OnnDiagnosis after-recovery` and compare against the pre-restart reading.
- **Retry manually.** If Passthrough is selected but AUTO is observed or a restore is pending, capture `Save-OnnDiagnosis retry-before`. Tap **Action** once. Check for `Restored Passthrough after HAL reset.` and confirm BYPASS with `Save-OnnDiagnosis retry-after`. Restore the original user mode via the menu and confirm it with `Save-OnnDiagnosis mode-restored`.

## Gotchas

- Android surround-format settings are separate. The overlay depends on the installed TV Settings build. Missing **Audio output mode** fails that path even if Action works.
- Postflash may succeed while reporting a selected non-Passthrough mode. A pending refresh can own a temporary Automatic selection. Wait for it to clear before deliberately selecting Automatic.
- A failed apply lock changes Action to a [retry request](install.md). Never tap it just to collect diagnostics. A disabled monitor, busy output or hidden PID blocks the restart test. Retain the refusal and avoid forcing the service down.
