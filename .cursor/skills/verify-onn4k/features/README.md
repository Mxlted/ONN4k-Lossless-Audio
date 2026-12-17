# onn 4K Pro verification map

Use this as the maintained list of user journeys. Read the [skill](../SKILL.md) for launch, doctor, proof capture and cleanup. Choose the row that matches the change.

| Feature | Entry points to cover | Strongest available proof |
| --- | --- | --- |
| [Build a Magisk ZIP](package.md) | Builder CLI, repeat build, invalid input | Retained ZIP, file checks and unchanged previous output |
| [Install and check the module](install.md) | Fresh install, update, ADB reports, Action retry, disable and remove | Magisk status and matching files after reboot |
| [Choose the output mode](output.md) | Action, TV settings, reboot, automatic and manual HAL recovery | Menu state plus a second reading from DroidAudio and the HAL |
| [Play lossless audio](formats.md) | TrueHD, DTS-HD and DTS:X, legacy tracks | Selected source track, live HDMI signal, audible output and receiver input |
| [Switch apps and resume](switching.md) | Home, quick launch, direct switch, encoded round trip, rapid resume, exclusions | Paired player and receiver observations across the entire transition |

## Baseline preconditions

- Start from the checkout root. Launch once per run, use the returned `$run` and check `python -B $control doctor $run`. A fresh host run requires no seed data.
- Use the packaged module for offline simulation. One `simulate` run serves all related rows. The host tests provide their own data. Their reports are supporting evidence for the device rows.
- For live checks use one identified, authorized 2026 onn 4K Pro (`jarvis2`), Android TV 14, Magisk root and the matching checkout. Confirm the [firmware and audio chain](../../../../README.md#tested-on). Preserve the initial install state and selected mode. Never take over a user's playback.
- For an installed module, check postflash and define `Save-OnnDiagnosis` as in the skill. Capture a baseline. Record the player, version, passthrough configuration, source format, sample rate, channel count and receiver. No media, subscriptions or app credentials are bundled.

## Driving conventions

- Follow every entry point in the selected feature. Keep the sub-feature IDs separate. A repeated test uses a fresh run or distinct report names. The CLI refuses to overwrite an existing report.
- Map the same labels when using a remote. A direct activity launch skips the menu entry under test. Never substitute a Binder setter, a fabricated log or a test hook for the user's action.
- Confine writes to disposable fixtures unless the live change is in scope. Installation, reboots, mode changes, disabling, uninstalling and HAL restarts affect other users of the box.

## What simulate sets up

The Linux or WSL helper unpacks the verified ZIP into a new temporary tree, restores file modes, copies the builder, verifier and three shell tests with their runtime fixtures and directs their temporary files there. It disables the normal ADB lookup for these subprocesses. Each suite creates and removes its own fixtures.

- **Lifecycle** redirects the module's state and command paths, seeds a boot lock, modes and failure markers, substitutes Magisk install callbacks, properties, compatibility and mount status, shortens waits and feeds synthetic logcat events. Real local child processes and a FIFO exercise the supervisor. The test removes the temporary install during an uninstall and simulates a reinstall.
- **Verifier** generates the check script locally, removes the fixture's installer script and changes its description as an installed module would. It supplies root identity, a device/kernel/codec tuple, service and listener state, a policy, wrapper bytes, a patched US HAL and regular files in place of mounts. It simulates a HAL restart by changing a PID file and injects missing, old or damaged data.
- **Runtime** supplies private proc and kernel data, firmware, mount and property records, service replies, player events, audio dumps and helper responses. It controls time, interrupts, refusals and restarts. Statements about HDMI in this transcript describe fixture data. The Java helper, decoder hardware, real apps and receiver still need their own checks.

## Proof and skip reporting

- For each ID record the entry point, action, command and exit status, observed result and artifact path. Distinguish host, simulated Android and actual device evidence. Save before and after observations, including failed attempts.
- A missing required clip, matching firmware, menu, root permission, second app or other seed is a **failed precondition**. Give the attempted step and reason. Record out-of-scope disruptive paths as untested. Never count an unexercised entry as passing.
- Add new entry points to the matching feature as they ship. Keep the four headings and update gotchas whenever a missing precondition blocks a journey.
