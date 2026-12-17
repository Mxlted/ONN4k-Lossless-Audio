import contextlib
import io
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from tools import verify_on_device as verify


class VerificationTests(unittest.TestCase):
    def test_only_opt_in_recovery_can_request_restart(self):
        for action in ("preflight", "postflash", "all"):
            self.assertIn(f"command_name={action}\n".encode(), verify.probe(action))
            with self.assertRaises(ValueError):
                verify.probe(action, True)
        with self.assertRaises(ValueError):
            verify.probe("recovery")
        with self.assertRaises(ValueError):
            verify.probe("preflight; exit 0")
        self.assertIn(b"command_name=recovery\n", verify.probe("recovery", True))

    @patch.object(verify, "default_adb", return_value="fake-adb")
    @patch.object(verify.subprocess, "run")
    def test_adb_serial_report_and_failure_propagation(self, run, adb):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            path = Path(tmp) / "report.txt"
            run.return_value = subprocess.CompletedProcess([], 0, b"Verification passed.\n")
            self.assertEqual(verify.main(["-s", "test:5555", "all", "-o", str(path)]), 0)
            self.assertEqual(path.read_text(), "Verification passed.\n")
            self.assertEqual(run.call_args.args[0],
                             ["fake-adb", "-s", "test:5555", "shell", "-T", verify.REMOTE])
            self.assertIn(b"command_name=all\n", run.call_args.kwargs["input"])
            with self.assertRaises(SystemExit):
                verify.main(["preflight", "-o", str(path)])
            run.assert_called_once()
            for rc, data in [(1, b"Verification passed.\n"), (0, b"disconnected"), (0, b"")]:
                run.return_value = subprocess.CompletedProcess([], rc, data)
                self.assertEqual(verify.main(["postflash"]), 1)
            run.side_effect = subprocess.TimeoutExpired("adb", 90)
            self.assertEqual(verify.main(["preflight"]), 1)
