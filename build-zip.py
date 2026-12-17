#!/usr/bin/env python3
"""Build the Magisk ZIP from a fixed manifest, on Windows or Unix."""
from pathlib import Path
from tempfile import TemporaryDirectory
import hashlib
import re
import zipfile

ROOT = Path(__file__).resolve().parent
INSTALLER = 'META-INF/com/google/android/update-binary'
TEXT = (
    INSTALLER, 'META-INF/com/google/android/updater-script', 'module.prop',
    'service.sh', 'customize.sh', 'uninstall.sh', 'action.sh',
    'common/compat.sh', 'common/mode.sh', 'common/apply.sh', 'common/dtshd.sh',
    'common/policy.awk', 'common/home.sh', 'common/paused.awk', 'common/watch.sh',
)
HALS = {'hal/audio.primary.amlogic.patched.so': 'HAL_PATCHED_CA',
        'hal/audio.primary.amlogic.patched.us.so': 'HAL_PATCHED_US'}
DECODER = 'hal/libHwAudio_dtshd.so'
HELPER = 'common/PausedTrack.jar'
BINARY = (*HALS, DECODER, HELPER, 'kernel/t9015rate.ko',
          'system/product/overlay/OnnTrueHDSettingsOverlay.apk')


def payload(root=ROOT):
    source = root / 'module'
    entries = {}
    for name in (*TEXT, *BINARY):
        data = (source / name).read_bytes()
        if not data:
            raise ValueError(f'Empty module file: {name}')
        if name in TEXT:
            data = data.replace(b'\r\n', b'\n')
            if b'\r' in data or b'\0' in data or data.startswith(b'\xef\xbb\xbf'):
                raise ValueError(f'Unexpected line endings, NUL or BOM: {name}')
        entries[name] = data

    prop = dict(line.split('=', 1) for line in entries['module.prop'].decode().splitlines() if '=' in line)
    version = prop['version']
    if not re.fullmatch(r'v[\w.-]+', version):
        raise ValueError('Invalid version in module.prop')
    compat = entries['common/compat.sh'].decode().splitlines()
    for name, constant in HALS.items():
        digest = hashlib.sha256(entries[name]).hexdigest()
        if f'{constant}={digest}' not in compat:
            raise ValueError(f'{name} does not match {constant}')
    rebuilt = root / 'src/dtshd/libHwAudio_dtshd.so'
    if rebuilt.exists() and rebuilt.read_bytes() != entries[DECODER]:
        raise ValueError('Stale decoder in module/. Run sh src/dtshd/build.sh --install')
    if entries[DECODER][:6] != b'\x7fELF\x01\x01' or entries[DECODER][16:20] != b'\x03\x00\x28\x00':
        raise ValueError('Expected an ARM32 little-endian decoder shared library')
    if hashlib.sha256(entries['kernel/t9015rate.ko']).hexdigest() != (
            '455884ee87a75ef47731c6653c17cb813cefb066ee41bbc4137ad1fec86eee61'):
        raise ValueError('Expected the original t9015rate kernel helper')
    with zipfile.ZipFile(source / HELPER) as jar:
        if not jar.read('classes.dex').startswith(b'dex\n'):
            raise ValueError('Invalid paused track helper')
    return entries, version


def validate_archive(archive):
    """Check the install contract independently of TEXT, BINARY and payload()."""
    installer = 'META-INF/com/google/android/update-binary'
    required = {
        installer, 'META-INF/com/google/android/updater-script', 'module.prop',
        'customize.sh', 'service.sh', 'action.sh', 'uninstall.sh',
        'common/apply.sh', 'common/compat.sh', 'common/dtshd.sh', 'common/mode.sh',
        'common/watch.sh', 'common/home.sh', 'common/paused.awk', 'common/policy.awk',
        'common/PausedTrack.jar', 'kernel/t9015rate.ko', 'hal/libHwAudio_dtshd.so',
        'hal/audio.primary.amlogic.patched.so', 'hal/audio.primary.amlogic.patched.us.so',
        'system/product/overlay/OnnTrueHDSettingsOverlay.apk',
    }
    names = archive.namelist()
    missing = required.difference(names)
    if missing:
        raise ValueError(f'Missing required ZIP entries: {sorted(missing)}')
    if len(set(names)) != len(names):
        raise ValueError('Duplicate ZIP entries')
    for item in archive.infolist():
        name = item.filename
        mode = 0o100755 if name == installer or name.endswith('.sh') else 0o100644
        if item.create_system != 3 or item.external_attr >> 16 != mode:
            raise ValueError(f'Bad mode: {name}')
        if item.file_size == 0:
            raise ValueError(f'Empty ZIP entry: {name}')


def build(root=ROOT):
    entries, version = payload(root)
    output = root / f'onn-lossless-passthrough-{version}.zip'
    with TemporaryDirectory(dir=root) as tmp:
        staged = Path(tmp) / output.name
        with zipfile.ZipFile(staged, 'w') as archive:
            for name, data in sorted(entries.items()):
                info = zipfile.ZipInfo(name, (2026, 11, 16, 0, 0, 0))
                info.create_system = 3  # Unix permissions, even on Windows
                mode = 0o755 if name == INSTALLER or name.endswith('.sh') else 0o644
                info.external_attr = (0o100000 | mode) << 16
                archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
        with zipfile.ZipFile(staged) as archive:
            validate_archive(archive)
        staged.replace(output)
    return output


if __name__ == '__main__':
    print(build())
