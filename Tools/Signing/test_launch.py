"""CI simulator launch regressions using a synthetic install only."""
import importlib.util
from pathlib import Path
import plistlib
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import uuid

spec = importlib.util.spec_from_file_location("smoke_phone", Path(__file__).parents[1] / "smoke_phone.py")
phone = importlib.util.module_from_spec(spec)
spec.loader.exec_module(phone)


class LaunchTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.app = Path(folder.name)
        (self.app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "local.inboxrelay.smoke", "CFBundleExecutable": "InboxRelayPhone",
            "CFBundleSupportedPlatforms": ["iPhoneSimulator"]
        }))

    def test_slow_cleanup_preserves_install_timeout(self):
        def simulate(action, *args, **kw):
            if action == "create":
                return str(uuid.uuid4())
            if action in ("install", "shutdown"):
                raise subprocess.TimeoutExpired(action, kw["timeout"])

        with patch.object(phone, "simctl", side_effect=simulate) as calls, patch("builtins.print"), \
                self.assertRaises(subprocess.TimeoutExpired) as failure:
            phone.smoke(self.app, "phone", "runtime")
        self.assertEqual(failure.exception.cmd, "install")
        self.assertGreaterEqual(failure.exception.timeout, 300)
        self.assertEqual([c.args[0] for c in calls.call_args_list],
                         ["create", "bootstatus", "install", "shutdown", "delete"])

    def test_dead_process_still_fails(self):
        for state in ("Z /app/InboxRelayPhone", "S /app/OtherProcess"):
            with patch.object(phone, "simctl", side_effect=[str(uuid.uuid4()), "", "",
                             "local.inboxrelay.smoke: 737", "", ""]), patch.object(phone.time, "sleep"), \
                    patch.object(phone.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, state)), \
                    patch("builtins.print"), self.assertRaisesRegex(SystemExit, "exited or crashed"):
                phone.smoke(self.app, "phone", "runtime")
