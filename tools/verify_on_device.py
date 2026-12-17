#!/usr/bin/env python3
"""Run the local module's checks over rooted ADB, without staging files on the box."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PROBE = Path(__file__).with_name("verify.sh")
COMMANDS = ("preflight", "postflash", "all", "recovery")
REMOTE = "su -M -c 'ASH_STANDALONE=1 /data/adb/magisk/busybox sh -s'"


def probe(command, confirm=False):
    if command not in COMMANDS or (command == "recovery") != confirm:
        raise ValueError("Only recovery requires and accepts --confirm-mutate")
    entries, version = runpy.run_path(str(ROOT / "build-zip.py"))["payload"]()
    # Magisk removes customize.sh after installation. module.prop's description
    # changes at boot, so check its ID and version fields separately.
    props = dict(line.split("=", 1) for line in entries["module.prop"].decode().splitlines())
    hashes = "\n".join(
        f"{hashlib.sha256(data).hexdigest()}  {name}" for name, data in entries.items()
        if name not in ("module.prop", "customize.sh") and not name.startswith("META-INF/")
    )
    parts = [
        "MODDIR=/data/adb/modules/onn_lossless_passthrough",
        f"command_name={command}",
        f"expected_version={shlex.quote(version)}",
        f"expected_code={shlex.quote(props['versionCode'])}",
        f"expected_files={shlex.quote(hashes)}",
        f"policy_awk={shlex.quote(entries['common/policy.awk'].decode())}",
        entries["common/compat.sh"].decode(),
        entries["common/mode.sh"].decode(),
        entries["common/dtshd.sh"].decode(),
        PROBE.read_text(encoding="utf-8"),
    ]
    return ("\n".join(parts) + "\n").encode()


def default_adb():
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
               or Path.home() / "AppData/Local/Android/Sdk")
    exe = sdk / "platform-tools" / ("adb.exe" if os.name == "nt" else "adb")
    return os.environ.get("ADB") or shutil.which("adb") or (str(exe) if exe.is_file() else "adb")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=COMMANDS, help="Only recovery restarts the audio HAL")
    parser.add_argument("-s", "--serial", help="ADB target serial or host:port")
    parser.add_argument("-o", "--output", type=Path, help="Save a new text report")
    parser.add_argument("--confirm-mutate", action="store_true",
                        help="Allow one disruptive audio HAL restart for recovery")
    args = parser.parse_args(argv)
    try:
        script = probe(args.command, args.confirm_mutate)
    except ValueError as exc:
        parser.error(str(exc))
    cmd = [default_adb()]
    if args.serial:
        cmd.extend(["-s", args.serial])
    cmd.extend(["shell", "-T", REMOTE])
    try:
        if args.output and args.output.exists():
            parser.error("Choose an unused report filename")
        result = subprocess.run(cmd, input=script, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                timeout=180 if args.command == "recovery" else 90)
        report = result.stdout.decode("utf-8", errors="replace").replace("\r\n", "\n")
        print(report, end="")
        if args.output:
            with args.output.open("x", encoding="utf-8") as f:
                f.write(report)
        if result.returncode or not report.rstrip().endswith("Verification passed."):
            print("Verification failed or incomplete.", file=sys.stderr)
            return 1
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"Verification unavailable: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
