"""Host-only checks for the Magisk archive and offline patch guards."""
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("builder", ROOT / "build-zip.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


class PackageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.module = self.root / 'module'
        shutil.copytree(ROOT / 'module', self.module)

    def test_archive_matches_payload_on_windows_and_unix(self):
        first = builder.build(self.root).read_bytes()
        for name in builder.TEXT:
            f = self.module / name
            f.write_bytes(f.read_bytes().replace(b'\r\n', b'\n').replace(b'\n', b'\r\n'))
        (self.module / 'hal/audio.primary.amlogic.so').write_bytes(b'private stock copy')
        (self.module / 'disable').touch()
        output = builder.build(self.root)
        self.assertEqual(first, output.read_bytes())
        with zipfile.ZipFile(output) as z:
            builder.validate_archive(z)
            self.assertIsNone(z.testzip())
            self.assertEqual(z.namelist(), sorted((*builder.TEXT, *builder.BINARY)))
            self.assertFalse([n for n in z.namelist() if 'audio.primary' in n])
            for i in z.infolist():
                name = i.filename
                self.assertNotIn('\\', name)
                self.assertEqual(i.create_system, 3)
                script = name.endswith('.sh') or name == builder.INSTALLER
                self.assertEqual(i.external_attr >> 16, 0o100755 if script else 0o100644)
                if name in builder.TEXT:
                    self.assertNotIn(b'\r', z.read(name))
                else:
                    self.assertEqual(z.read(name), (self.module / name).read_bytes())

    def test_manifest_omission_cannot_replace_an_installable_zip(self):
        output = builder.build(self.root)
        original = output.read_bytes()
        for required in ('META-INF/com/google/android/update-binary',
                         'META-INF/com/google/android/updater-script', 'common/mode.sh', 'service.sh'):
            with self.subTest(required=required):
                self.assertTrue((self.module / required).is_file())
                incomplete = tuple(name for name in builder.TEXT if name != required)
                with patch.object(builder, 'TEXT', incomplete):
                    with self.assertRaisesRegex(ValueError, 'Missing required'):
                        builder.build(self.root)
                self.assertEqual(original, output.read_bytes())

    def test_rejects_nonexecutable_installer_and_script(self):
        with zipfile.ZipFile(builder.build(self.root)) as archive:
            for required in ('META-INF/com/google/android/update-binary', 'action.sh'):
                with self.subTest(required=required):
                    info = archive.getinfo(required)
                    with patch.object(info, 'external_attr', 0o100644 << 16):
                        with self.assertRaisesRegex(ValueError, 'Bad mode'):
                            builder.validate_archive(archive)

    def test_bad_helper_does_not_replace_existing_zip(self):
        output = builder.build(self.root)
        previous = output.read_bytes()
        (self.module / 'kernel/t9015rate.ko').write_bytes(b'damaged')
        with self.assertRaisesRegex(ValueError, 'kernel helper'):
            builder.build(self.root)
        self.assertEqual(previous, output.read_bytes())

    def test_pinned_kernel_helper_and_module_identity(self):
        with zipfile.ZipFile(builder.build(self.root)) as archive:
            self.assertIn('common/watch.sh', archive.namelist())
            self.assertIn(b'v22 in=', archive.read(builder.DECODER))
            prop = dict(line.split('=', 1) for line in archive.read('module.prop').decode().splitlines())
            self.assertEqual(prop['id'], 'onn_lossless_passthrough')
            self.assertEqual((prop['version'], prop['versionCode']), ('v2.4.2', '24'))
        (self.module / 'kernel/t9015rate.ko').write_bytes(b'wrong kernel helper')
        with self.assertRaisesRegex(ValueError, 'kernel helper'):
            builder.build(self.root)

    def test_update_metadata_points_to_a_matching_release(self):
        repo = 'https://github.com/Mxlted/ONN4k-Lossless-Audio'
        raw = 'https://raw.githubusercontent.com/Mxlted/ONN4k-Lossless-Audio/main/'
        lines = (ROOT / 'module/module.prop').read_text(encoding='utf-8').splitlines()
        prop = dict(line.split('=', 1) for line in lines)
        update = json.loads((ROOT / 'update.json').read_text(encoding='utf-8'))
        version, code = update['version'], update['versionCode']
        self.assertEqual(prop['updateJson'], raw + 'update.json')
        self.assertEqual(update['changelog'], raw + 'CHANGELOG.md')
        self.assertEqual(update['zipUrl'],
                         f'{repo}/releases/download/{version}/onn-lossless-passthrough-{version}.zip')
        # The checkout can be ahead of the last release, never behind it.
        self.assertIs(type(code), int)
        self.assertLessEqual(code, int(prop['versionCode']))
        if code == int(prop['versionCode']):
            self.assertEqual(version, prop['version'])
        changelog = (ROOT / 'CHANGELOG.md').read_text(encoding='utf-8').splitlines()
        self.assertIn(f'## {version}', changelog)

    def test_catches_missing_script_and_stale_native_build(self):
        rebuilt = self.root / 'src/dtshd/libHwAudio_dtshd.so'
        rebuilt.parent.mkdir(parents=True)
        rebuilt.write_bytes(b'new version')
        with self.assertRaisesRegex(ValueError, 'Stale decoder'):
            builder.build(self.root)
        rebuilt.unlink()
        (self.module / 'service.sh').unlink()
        with self.assertRaises(FileNotFoundError):
            builder.build(self.root)

    def test_boot_patch_matches_the_offline_hal_patchers(self):
        """Give both patchers one synthetic HAL and require identical output."""
        sys.path.insert(0, str(ROOT))
        self.addCleanup(sys.path.remove, str(ROOT))
        shell = (ROOT / 'module/common/dtshd.sh').read_text(encoding='utf-8')
        compat = (ROOT / 'module/common/compat.sh').read_text(encoding='utf-8')
        body = re.search(r'^patch_hal\(\) \{\n(.*?)^\}', shell, re.S | re.M).group(1).replace('\\\n', ' ')
        sites = re.findall(r'patch_at "\$2" \$\(\((\w+)\)\)\s+(\w+)\s+([\w${}]+)', body)
        self.assertEqual(len(sites), 3)
        for variant, script, prefix in (('CA', 'patch_hal', ''), ('US', 'patch_hal_us', 'US_')):
            with self.subTest(variant=variant):
                values = dict(re.findall(r'(code|call|gate)=(\w+)', re.search(
                    rf'HAL_STOCK_{variant}"\)(.*?);;', body).group(1)))
                patcher = importlib.import_module(script)
                for kind in ('STOCK', 'PATCHED'):
                    self.assertIn(f"HAL_{kind}_{variant}={getattr(patcher, f'{prefix}{kind}_SHA256')}\n", compat)
                edits = [(int(values.get(at, at), 16), bytes.fromhex(old),
                          bytes.fromhex(new.replace('${call}', values['call']))) for at, old, new in sites]
                stock = bytearray(1024 * 1024)
                for offset, old, _ in edits:
                    stock[offset:offset + len(old)] = old
                # The US patcher also decodes the original LDR and its literal.
                code = int(values['code'], 16)
                stock[code + 4:code + 8] = bytes.fromhex('41f29721')
                stock[code + 0x12:code + 0x14] = bytes.fromhex('454a')
                pool = ((code + 0x16) & ~3) + 0x45 * 4
                stock[pool:pool + 4] = ((0x47413 - (code + 0x20000 + 0x1c)) & 0xffffffff).to_bytes(4, 'little')
                expected = bytearray(stock)
                for offset, _, new in edits:
                    expected[offset:offset + len(new)] = new
                source, output = self.root / 'stock.so', self.root / 'patched.so'
                source.write_bytes(stock)
                pins = {f'{prefix}STOCK_SHA256': hashlib.sha256(stock).hexdigest(),
                        f'{prefix}PATCHED_SHA256': hashlib.sha256(expected).hexdigest()}
                with patch.multiple(patcher, **pins), patch('builtins.print'):
                    patcher.patch(str(source), str(output))
                self.assertEqual(output.read_bytes(), expected)

    def test_optimized_python_cannot_skip_input_checks(self):
        source, output = self.root / 'in.so', self.root / 'out.so'
        for script, size in [('patch_hal.py', 1209476), ('patch_hal_us.py', 1209456),
                             ('src/dtshd/patch_amladecs.py', 69612)]:
            with self.subTest(script=script):
                source.write_bytes(bytes(size))
                output.write_bytes(b'preserve')
                result = subprocess.run([sys.executable, '-O', str(ROOT / script), str(source), str(output)],
                                        capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b'ValueError', result.stderr)
                self.assertEqual(output.read_bytes(), b'preserve')

    def test_wrapper_only_changes_three_expected_sites(self):
        source, output = self.root / 'in.so', self.root / 'out.so'
        data = bytearray(69612)
        expected = bytearray(data)
        for offset, before, after in [
            (0x6490, '4ff03060', '4ff04060'),
            (0x64b6, '0221', '0821'),
            (0x64be, '18bf4bf68033', '00bf00bf00bf'),
        ]:
            end = offset + len(before)//2
            data[offset:end] = bytes.fromhex(before)
            expected[offset:end] = bytes.fromhex(after)
        source.write_bytes(data)
        subprocess.run([sys.executable, '-O', str(ROOT / 'src/dtshd/patch_amladecs.py'),
                        str(source), str(output)], check=True, capture_output=True)
        self.assertEqual(output.read_bytes(), expected)
        self.assertEqual(source.read_bytes(), data)


if __name__ == '__main__':
    unittest.main()
