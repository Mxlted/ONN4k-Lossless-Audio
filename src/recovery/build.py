#!/usr/bin/env python3
"""Compile a single read-only DEX jar using javac and the Android SDK's d8."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

here = Path(__file__).resolve().parent
dest = here.parents[1] / 'module/common/PausedTrack.jar'
d8 = sys.argv[1] if len(sys.argv) == 2 else ('d8.bat' if os.name == 'nt' else 'd8')
compiler = shutil.which(d8)
if not compiler:
    sys.exit('Pass the path to d8 in the Android SDK build-tools folder.')
align = Path(compiler).with_name('zipalign.exe' if os.name == 'nt' else 'zipalign')
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run(['javac', '--release', '11', '-g:none', '-d', tmp, str(here / 'PausedTrack.java')], check=True)
    subprocess.run([compiler, '--release', '--min-api', '34', '--output', tmp,
                    str(Path(tmp) / 'PausedTrack.class')], check=True)
    dex = (Path(tmp) / 'classes.dex').read_bytes()
    raw = Path(tmp) / 'helper.jar'
    with zipfile.ZipFile(raw, 'w') as jar:
        info = zipfile.ZipInfo('classes.dex', (2026, 11, 16, 0, 0, 0))
        info.create_system = 3
        info.external_attr = 0o100444 << 16
        jar.writestr(info, dex)
    staged = dest.with_suffix('.new')
    subprocess.run([str(align), '-f', '4', str(raw), str(staged)], check=True)
    staged.replace(dest)
print(dest)
