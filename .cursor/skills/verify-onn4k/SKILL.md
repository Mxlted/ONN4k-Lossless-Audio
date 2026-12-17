---
name: verify-onn4k
description: "Verify the onn 4K Pro Lossless Audio Passthrough Magisk module. Use for ZIP builds, Magisk Action, rooted ADB checks, HDMI playback, app switching or recovery changes."
---

# Verify onn 4K Pro Lossless Audio Passthrough

Choose the checks for your change from the [feature map](features/README.md). Use a real device to confirm receiver lock, audible sound or picture on resume.

## Launch

From the checkout root in PowerShell, use Python 3 with the checked-in payload. No server, ports, keys, SDK or root are needed for the host run. Each build or simulation owns a fresh working directory and removes it on exit.

```powershell
$control = '.cursor/skills/verify-onn4k/verify.py'
$run = python -B $control launch
if ($LASTEXITCODE -ne 0) { throw 'Launch failed. Read the printed evidence log.' }
Get-Content -LiteralPath "$run/launch.log"
```

Launch runs `python build-zip.py` in a temporary copy of `module/` with any local `src/dtshd/libHwAudio_dtshd.so` so the builder can detect stale rebuilds. Check `launch.log` for `READY onn_lossless_passthrough` and `PASS launch`. Keep `$run` for the remaining checks on that ZIP.

For an authorized hardware run, start with the [install recipe](features/install.md). Magisk starts `service.sh` at boot. Never start it by hand. Allow about a minute after reboot and require the device checks below before playback. One operator per box. The module, HDMI link and sound mode are shared even between ADB clients.

## Doctor

Run this first on a problem and again after cleanup. It reads the retained archive and current checkout without rebuilding or writing a report.

```powershell
python -B $control doctor $run
if ($LASTEXITCODE -ne 0) { throw 'Check the failed entry and launch a fresh run after fixing it.' }
```

Doctor checks the ZIP against the launch SHA-256 and compares each entry's path, order, Unix permissions and contents with the checkout. Check the reported ID, version and version code against [module.prop](../../../module/module.prop). Different builds can share a version name.

### Checking a real box

Use this section only for an authorized target. Set `ANDROID_SERIAL` to the known unit and verify it against `devices -l`. The repo resolves `ADB`, PATH, then the Android SDK. The box needs root granted to ADB and Magisk BusyBox. Stop on an ambiguous, offline or unauthorized target.

```powershell
$serial = $env:ANDROID_SERIAL
if ([string]::IsNullOrWhiteSpace($serial)) { throw 'Identify the test box first.' }
$adb = python -B -c "from tools.verify_on_device import default_adb; print(default_adb())"
& $adb devices -l
& $adb -s $serial get-state
```

Require `device`. Use the read-only command for the current phase. Before installation run `python -B tools/verify_on_device.py preflight -s $serial`. For an installed module run `python -B tools/verify_on_device.py postflash -s $serial`. Require exit 0 and the final line `Verification passed.`. For lossless playback also require `PASS  HAL in BYPASS`. A mode warning can still exit 0. Check listener status before Home tests.

## Drive

Run the [package checks](features/package.md) with the same Python installation used for launch.

```powershell
python -B $control package $run
if ($LASTEXITCODE -ne 0) { throw 'Read package.log' }
```

For simulated Android coverage, use Linux with Python 3, BusyBox ash and normal shell utilities. Run `python3 -B .cursor/skills/verify-onn4k/verify.py simulate "$run"` from the same checkout. In PowerShell use Ubuntu WSL. The fallback below looks for a previously unpacked BusyBox from this project's host tests.

```powershell
$simulate = @'
if ! command -v busybox >/dev/null; then
    for bin in "$HOME"/.cache/onn-home.*/tools/usr/bin; do
        if [ -x "$bin/busybox" ]; then export PATH="$bin:$PATH"; break; fi
    done
fi
exec python3 -B "$1" simulate "$2"
'@
wsl.exe -d Ubuntu --exec sh -ec ($simulate.Replace("`r", "")) sh $control $run
if ($LASTEXITCODE -ne 0) { throw 'Read simulate.log and check Linux dependencies.' }
```

After installation, use this block once in the PowerShell session that selected the device. It saves a new report for each named moment. Magisk **Action** without `--diagnose` can clear a lock, write a mode or open Settings.

```powershell
function Save-OnnDiagnosis([string]$Step) {
    $file = Join-Path $run "$Step.txt"
    if (Test-Path -LiteralPath $file) { throw "Choose a new step name for $file" }
    $probe = "su -c '/data/adb/magisk/busybox sh /data/adb/modules/onn_lossless_passthrough/action.sh --diagnose'"
    & $adb -s $serial shell $probe 2>&1 | Tee-Object -FilePath $file
    $rc = $LASTEXITCODE
    Write-Output "diagnose $Step exit=$rc"
    if ($rc -ne 0 -or !(Select-String -LiteralPath $file -SimpleMatch 'onn 4K Pro Lossless Audio Passthrough')) {
        throw "No valid diagnosis for $Step"
    }
}
Save-OnnDiagnosis baseline
```

For authorized remote actions use the TV remote or single ADB keys. Confirm the visible focus before selecting a control with `& $adb -s $serial shell input keyevent KEYCODE_DPAD_CENTER`. Use `KEYCODE_HOME` for Home and `KEYCODE_BACK` for Back. Record the screen and action. Avoid blind key sequences, global media keys and direct activity launches that bypass the menu being tested.

## Evidence

- Keep `build/verify-onn4k/run-*/` local. It holds the ZIP, `sha256.txt` and logs for `launch`, `package` and `simulate`. Each command writes its log once per run, including stdout, stderr, exit codes and cleanup checks.
- Use the mapped public entry points. Record the feature ID, action, before/after state and independent side effect. For a live session use `Start-Transcript -LiteralPath "$run/device.log" -NoClobber` before commands, print `$LASTEXITCODE` after each CLI call and stop the transcript in cleanup. Record remote actions, format, audible output and TV or receiver photos alongside the reports. Keep device identifiers and private media out of shared evidence.
- Verify read-only claims. The lifecycle trace checks that diagnosis preserved the lock, pending state and description and produced no mode writes. The probe fixture checks the simulated HAL PID before a requested restart. For a live comparison collect diagnostics on both sides and compare PID, output mode, pending flags and status. Investigate concurrent monitor changes before attributing them to a command.
- Label simulations explicitly and include the [fixture setup](features/README.md#what-simulate-sets-up) in the handoff. Only substitute external boundaries in new tests. No Magisk install, physical reboot, kernel load, real Binder transaction, player or receiver is exercised by these fixtures.

## Cleanup

The helper waits for its children and removes each temporary tree on success and exceptions. Linux tests use separate process groups. On failure inspect the printed log and the `Scratch:` path. Confirm the path is gone before retrying with a new launch. Never delete the proof directory or kill processes by name.

For a live run stop only the playback you started, restore any settings you changed, close the menus you opened and run `Stop-Transcript` if you started it. Leave shared ADB servers and existing installs running. Removal and HAL restarts are separate, disruptive tests.

```powershell
python -B $control doctor $run
Get-ChildItem -LiteralPath $run
Get-Content -LiteralPath "$run/launch.log" -Tail 3
```

Require exit 0 from doctor, a nonempty ZIP and the matching `PASS` line in each selected log. A failed run keeps its evidence.

## Helpers

- [verify.py](verify.py) provides `launch`, `doctor`, `package` and `simulate` as invoked above. Run `python -B $control --help` for the command list. These are short-lived, noninteractive processes with captured streams.
- `simulate` runs `tests/test_lifecycle.sh`, `tests/test_verify.sh` and `tests/test_runtime.sh` on the extracted ZIP. Inspect the trace for the Action calls and their assertions.
- [verify_on_device.py](../../../tools/verify_on_device.py) streams the checkout's checks over ADB. The [recovery guide](../../../docs/playback-and-recovery.md) explains startup, warning states and player limitations.
