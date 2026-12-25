#!/usr/bin/env python3
"""Verify the Magisk ZIP and run the offline BusyBox tests."""
import argparse
from contextlib import suppress
import hashlib
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[3]
PROOF = ROOT / "build/verify-onn4k"
BUILDER = "build-zip.py"
DECODER = Path("src/dtshd/libHwAudio_dtshd.so")
LINUX = sys.platform == "linux"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else None


def checkout_zips():
    return {f.name: digest(f) for f in ROOT.glob("onn-lossless-passthrough-*.zip")}


def doctor(run):
    builder = runpy.run_path(str(ROOT / BUILDER))
    entries, version = builder["payload"]()
    archive = run / f"onn-lossless-passthrough-{version}.zip"
    checksum = digest(archive)
    require(checksum == (run / "sha256.txt").read_text().strip(), "ZIP missing or hash changed")
    with zipfile.ZipFile(archive) as z:
        builder["validate_archive"](z)
        require(z.namelist() == sorted(entries), "Unexpected, missing or duplicate ZIP entries")
        for item in z.infolist():
            name = item.filename
            require(z.read(item) == entries[name], f"Stale or invalid entry: {name}")

    props = dict(line.split("=", 1) for line in entries["module.prop"].decode().splitlines())
    require(props["id"] == "onn_lossless_passthrough", "Wrong module ID")
    require(props["version"] == version and props["versionCode"].isdigit(), "Bad version")
    return archive, (f"READY {props['id']} {version} code {props['versionCode']} "
                     f"({len(entries)} entries) SHA-256 {checksum}")


def invoke(work, log, *args, expected_error=None):
    print(f"\n$ {' '.join(args)}", file=log, flush=True)
    # A failed shell test can leave its listener and uninstall worker running.
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", TMPDIR=str(work),
               ADB=str(work / "no-adb"))
    with subprocess.Popen(args, cwd=work, env=env, start_new_session=LINUX,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          stdin=subprocess.DEVNULL) as proc:
        out = err = b""
        try:
            out, err = proc.communicate(timeout=180)
        finally:
            if LINUX and proc.returncode != 0:
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)
            if proc.returncode is None:
                proc.kill()
                out, err = proc.communicate()
            for label, data in (("stdout", out), ("stderr", err)):
                print(label + ":", data.decode(errors="replace").replace("\r\n", "\n"),
                      sep="\n", file=log)
            print(f"exit={proc.returncode}", file=log, flush=True)
    if expected_error:
        require(proc.returncode != 0 and expected_error in err, "Expected rejection missing")
    else:
        require(proc.returncode == 0, f"{args[-1]} failed (exit {proc.returncode})")


def build(work, run, log, *, rebuild=False):
    shutil.copy2(ROOT / BUILDER, work)
    shutil.copytree(ROOT / "module", work / "module")
    # The builder checks an optional local rebuild even though Git ignores it.
    if (ROOT / DECODER).exists():
        (work / DECODER.parent).mkdir(parents=True)
        shutil.copy2(ROOT / DECODER, work / DECODER)
    if rebuild:
        (work / "module/disable").touch()
        print("Added module/disable to the scratch copy only", file=log)
    invoke(work, log, sys.executable, BUILDER)
    archives = list(work.glob("*.zip"))
    require(len(archives) == 1, "Expected exactly one generated ZIP")
    output = archives[0]
    checksum = digest(output)
    if not rebuild:
        shutil.copy2(output, run / output.name)
        (run / "sha256.txt").write_text(checksum + "\n", encoding="ascii")
        return

    require(checksum == digest(run / output.name), "Rebuild differs from launch ZIP")
    print(f"Rebuild excluded disable and matched launch ZIP: {checksum}", file=log)
    helper = work / "module/kernel/t9015rate.ko"
    print("Appending one byte to the scratch kernel helper", file=log)
    with helper.open("ab") as f:
        f.write(b"!")
    invoke(work, log, sys.executable, BUILDER, expected_error=b"Expected the original t9015rate kernel helper")
    require(digest(output) == checksum, "Failed build replaced the previous ZIP")
    print(f"After rejection the scratch ZIP still hashes to {checksum}", file=log)


def simulate(work, archive, log):
    require(LINUX and shutil.which("busybox"),
            "Use Linux or WSL with BusyBox on PATH for simulate")
    print("SIMULATED Android. Running repository tests against the verified ZIP.", file=log)
    with zipfile.ZipFile(archive) as z:
        for item in z.infolist():
            Path(z.extract(item, work / "module")).chmod((item.external_attr >> 16) & 0o777)
    for name in (BUILDER, "tools/verify.sh", "tools/verify_on_device.py"):
        (work / name).parent.mkdir(exist_ok=True)
        shutil.copy2(ROOT / name, work / name)
    shutil.copytree(ROOT / "tests/runtime", work / "tests/runtime")
    for name in ("tests/test_lifecycle.sh", "tests/test_verify.sh", "tests/test_runtime.sh"):
        shutil.copy2(ROOT / name, work / name)
        trace = ["-x"] if name == "tests/test_lifecycle.sh" else []
        invoke(work, log, "busybox", "ash", *trace, name)


def run_check(action, run, work, log):
    if action == "launch":
        build(work, run, log)
        return

    archive, status = doctor(run)
    print(status, file=log)
    if action == "simulate":
        simulate(work, archive, log)
    else:
        build(work, run, log, rebuild=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("launch", help="build once and print a new evidence path")
    for name, help_text in (
        ("doctor", "compare the retained ZIP to this checkout without writing"),
        ("package", "test reproducibility and rejection of a damaged kernel helper"),
        ("simulate", "run Linux BusyBox tests on the packaged module"),
    ):
        commands.add_parser(name, help=help_text).add_argument("run", type=Path, help="path from launch")
    args = parser.parse_args()
    if args.action == "launch":
        PROOF.mkdir(parents=True, exist_ok=True)
        run = Path(tempfile.mkdtemp(dir=PROOF, prefix="run-"))
    else:
        run = args.run.resolve()
        require(run.parent == PROOF.resolve() and run.is_dir(), "Expected a run from launch")
    if args.action == "doctor":
        print(doctor(run)[1])
        return

    path = run / f"{args.action}.log"
    print(f"Evidence: {path}", file=sys.stderr)
    with path.open("x", encoding="utf-8") as log:
        original = checkout_zips()
        scratch = tempfile.TemporaryDirectory(prefix="onn-", dir="/tmp" if LINUX else None)
        work = Path(scratch.name)
        try:
            with scratch:
                print(f"Scratch: {work}", file=log, flush=True)
                run_check(args.action, run, work, log)
        except Exception as exc:
            print(f"FAIL {exc}", file=log)
            raise
        finally:
            require(not work.exists(), "Scratch cleanup failed")
            require(original == checkout_zips(), "Checkout ZIPs changed during verification")
            print("Scratch removed. Checkout ZIPs unchanged.", file=log)
        print(doctor(run)[1], f"PASS {args.action}", sep="\n", file=log)
    print(run.relative_to(ROOT).as_posix() if args.action == "launch" else f"PASS {args.action}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.TimeoutExpired, zipfile.BadZipFile) as exc:
        sys.exit(f"FAIL {exc}")
