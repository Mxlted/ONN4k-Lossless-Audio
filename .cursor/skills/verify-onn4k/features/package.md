# Build a Magisk ZIP

The builder turns the current module into a versioned installation ZIP. Rebuilding unchanged inputs should reproduce it. A damaged kernel helper should leave the previous good ZIP usable.

## Sub-features

- `package-build` creates the versioned ZIP from a clean output directory.
- `package-repeat` keeps local disable markers out of the archive.
- `package-reject` refuses a corrupted kernel helper and preserves the previous output.

## How to get to it (user POV)

Run `python build-zip.py` from the checkout root, or `python3 build-zip.py` on Linux. The path printed on success points to the ZIP a user selects in Magisk.

## Driving it with verify.py

**Preconditions**

Use one Python installation for both builds. Start from the [Launch](../SKILL.md#launch) block with the checked-in module and no changes during the run.

- **Build.** Run `$run = python -B $control launch` once. Check `Get-Content -LiteralPath "$run/launch.log"` for the real builder command, printed ZIP path and exit 0. The temporary output is copied to `$run` before cleanup.
- **Inspect.** Run `python -B $control doctor $run`. Expect the local ID, version, code, entry count and SHA-256. The ZIP must have its installer at the root-relative `META-INF/com/google/android/update-binary`, an executable installer, the updater script, executable shell scripts and matching payload bytes. The builder and doctor check required paths and modes independently of the build manifest. The host package tests omit required entries in turn and check that each failed rebuild preserves the previous ZIP.
- **Rebuild and reject.** Run `python -B $control package $run` once. Require `PASS package`. Read `Get-Content -LiteralPath "$run/package.log"`. The rerun with an extra `module/disable` must exit 0 with identical bytes. The next invocation with one byte appended to the scratch kernel helper must exit nonzero and name `t9015rate`.
- **Confirm persistence.** Run `Get-FileHash -Algorithm SHA256 -Path "$run/*.zip"`. Compare the hash with `sha256.txt` and both hashes in `package.log`. Require `Scratch removed. Checkout ZIPs unchanged.` and run doctor again.

## Gotchas

- Running the bare builder in the checkout can replace a release ZIP of the same version. The helper runs that CLI in an empty output tree.
- The builder checks a locally rebuilt decoder even when Git ignores it. A stale decoder, missing JAR or mismatched kernel helper is a real failure. Keep the diagnostic and fix the input before trying again.
- The nonzero exit belongs to the last child command only. An error from the helper itself fails the journey. A host pass proves packaging alone.
