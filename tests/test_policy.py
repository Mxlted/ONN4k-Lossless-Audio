"""Independently parse the output of the device's policy generator."""
from pathlib import Path
import shutil
import subprocess
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
AWK = [shutil.which('busybox'), 'awk'] if shutil.which('busybox') else [shutil.which('awk')]
SOURCE = (ROOT / 'tests/runtime/policy.xml').read_text(encoding='utf-8')
LIMITS = ' maxOpenCount="2" maxActiveCount="1"'
COMMENT = '  <!-- maxOpenCount="1" maxActiveCount="2" -->'


@unittest.skipUnless(AWK[0], 'Requires BusyBox or awk')
class PolicyTests(unittest.TestCase):
    def transform(self, source, verify=False, valid=True):
        run = subprocess.run([*AWK, '-v', f'verify={int(verify)}', '-f', str(ROOT / 'module/common/policy.awk')],
                             input=source, capture_output=True, text=True)
        self.assertEqual(run.returncode == 0, valid, run.stderr or run.stdout)
        return run.stdout

    def test_comments_survive_and_real_ports_get_limits(self):
        source = SOURCE.replace('AUDIO_OUTPUT_FLAG_DIRECT">', 'AUDIO_OUTPUT_FLAG_DIRECT">' + COMMENT)
        source = source.replace('role="source">', 'role="source" maxOpenCount="1">' + COMMENT)
        generated = self.transform(source)
        self.assertEqual(generated.count(COMMENT), 2)
        ports = {port.get('name'): port for port in ET.fromstring(generated).iter('mixPort')}
        for name in ('compress offload', 'ms12 direct'):
            self.assertEqual(ports[name].get('maxOpenCount'), '2')
            self.assertEqual(ports[name].get('maxActiveCount'), '1')
        self.assertEqual(self.transform(generated), generated)
        self.transform(generated, verify=True)

    def test_single_quoted_role(self):
        source = SOURCE.replace('role="source"', "role='source'")
        generated = self.transform(source)
        self.transform(generated, verify=True)
        self.assertEqual(generated.count(LIMITS), 2)
        self.assertEqual(generated.count("role='source'"), source.count("role='source'"))

    def test_commented_limits_do_not_satisfy_verification(self):
        generated = self.transform(SOURCE)
        self.assertEqual(generated.count(LIMITS), 2)
        for name in ('compress offload', 'ms12 direct'):
            tag = next(line for line in generated.splitlines() if f'name="{name}"' in line)
            commented = tag.replace(LIMITS, '') + '<!--' + LIMITS + ' -->'
            damaged = generated.replace(tag, commented)
            self.transform(damaged, verify=True, valid=False)
            self.transform(self.transform(damaged), verify=True)

    def test_ambiguous_markup_rejected(self):
        for prefix in ('<!-- old -->', '<unexpected/>'):
            self.transform(SOURCE.replace('<mixPort name="ms12', prefix + '<mixPort name="ms12'), valid=False)
