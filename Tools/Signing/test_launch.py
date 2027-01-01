"""CI simulator launch regressions using a synthetic install only."""
import importlib.util
from pathlib import Path
import plistlib
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import uuid
import os
import json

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

    def test_never_touches_a_local_phone(self):
        with patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}, clear=True), patch.object(phone, "simctl") as run:
            with self.assertRaises(SystemExit):
                phone.main()
            run.assert_not_called()

    def test_selects_only_available_shutdown_iphones(self):
        udid = str(uuid.uuid4()).upper()
        devices = {"example.iOS-27-2": [{"name": "iPhone 18", "udid": udid, "state": "Shutdown"},
                                        {"name": "iPhone 17", "state": "Booted"},
                                        {"name": "iPad Air", "state": "Shutdown"}],
                   "example.iOS-26-5": [{"name": "iPhone 16", "state": "Shutdown", "udid": str(uuid.uuid4())}]}
        with patch.object(phone, "simctl", return_value=json.dumps({"devices": devices})), patch("builtins.print"):
            self.assertEqual(phone.phone(), udid)

    def test_slow_cleanup_preserves_install_timeout(self):
        def simulate(action, *args, **kw):
            if action in ("install", "shutdown"):
                raise subprocess.TimeoutExpired(action, kw["timeout"])

        env = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_TEMP": str(self.app)}
        with patch.dict(os.environ, env, clear=True), patch.object(phone, "phone", return_value="id"), \
                patch.object(phone, "simctl", side_effect=simulate) as calls, patch("builtins.print"), \
                patch.object(phone.subprocess, "run"), patch.object(Path, "read_bytes", return_value=(self.app / "Info.plist").read_bytes()), \
                self.assertRaises(subprocess.TimeoutExpired) as failure:
            phone.main()
        self.assertEqual(failure.exception.cmd, "install")
        self.assertGreaterEqual(failure.exception.timeout, 300)
        self.assertEqual([c.args[0] for c in calls.call_args_list], ["boot", "bootstatus", "install", "shutdown"])

    def test_slow_compiler_does_not_boot_a_phone_or_hide_the_timeout(self):
        env = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_TEMP": str(self.app)}
        with patch.dict(os.environ, env, clear=True), patch.object(phone, "phone", return_value="id"), \
                patch.object(phone, "simctl") as calls, patch("builtins.print"), \
                patch.object(phone.subprocess, "run", side_effect=subprocess.TimeoutExpired("xcodebuild", 900)), \
                self.assertRaises(subprocess.TimeoutExpired) as failure:
            phone.main()
        self.assertEqual(failure.exception.cmd, "xcodebuild")
        calls.assert_not_called()

    def test_dead_process_still_fails(self):
        for state in ("Z /app/InboxRelayPhone", "S /app/OtherProcess"):
            with patch.object(phone, "simctl", side_effect=["", "", "local.inboxrelay.smoke: 737", ""]), \
                    patch.object(phone.time, "sleep"), patch("builtins.print"), \
                    patch.object(phone.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, state)), \
                    self.assertRaisesRegex(SystemExit, "exited or crashed"):
                phone.smoke(self.app, "id", self.app / "screenshot")
