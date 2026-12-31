"""Test only synthetic inputs. No online requests or real keys."""
from contextlib import nullcontext
import os
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import personal
import testflight as tf

FAKE = "\n".join(["EXAMPLE123", "12345678-abcd-abcd-abcd-123456789abc",
                  "-----BEGIN PRIVATE KEY-----", "dGVzdA==", "-----END PRIVATE KEY-----"])


class FlightTests(unittest.TestCase):
    def setUp(self):
        output = patch("builtins.print")
        self.printed = output.start()
        self.addCleanup(output.stop)
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)

    def test_malformed_inputs_never_fall_back_or_log_credentials(self):
        for value in [FAKE.replace("EXAMPLE123", "../../secret"), "bad key", FAKE + "\nEXTRA"]:
            with self.assertRaises(SystemExit) as failure:
                tf.apple_auth(value, self.folder)
            self.assertNotIn(value, str(failure.exception))
            self.assertEqual(list(self.folder.iterdir()), [])

    def test_upload_is_internal_and_both_steps_use_cloud_signing(self):
        for platform in tf.PLATFORMS:
            folder = self.folder / platform
            folder.mkdir()
            flags = tf.apple_auth(FAKE.replace("\n", "\r\n"), folder)
            self.assertEqual(flags[-1].stat().st_mode & 0o777, 0o600)
            with patch.object(tf, "run") as run, patch.object(tf, "inspect_archive") as verify:
                self.assertTrue(tf.archive_and_deliver(platform, folder, "example.id", "EXAMPLETEA",
                                                        {}, "42.2", flags))
                verify.assert_called_once()
                self.assertEqual(run.call_count, 2)
                archive, upload = [call.args for call in run.call_args_list]
                self.assertIn("CODE_SIGN_STYLE=Automatic", archive)
                self.assertIn("CURRENT_PROJECT_VERSION=42.2", archive)
                self.assertIn("-exportArchive", upload)
                self.assertEqual("RELAY_MAC_SANDBOX=YES" in archive, platform == "Mac")
                for args in (archive, upload):
                    self.assertIn("-allowProvisioningUpdates", args)
                    self.assertIn("-authenticationKeyPath", args)
                    self.assertNotIn("dGVzdA==", str(args))
            options = plistlib.loads((folder / "ExportOptions.plist").read_bytes())
            self.assertTrue(options["testFlightInternalTestingOnly"])
            self.assertEqual(options["method"], "app-store-connect")
            self.assertEqual(options["destination"], "upload")
            self.assertEqual(options["signingStyle"], "automatic")

    def test_missing_key_only_archives_offline(self):
        with patch.object(tf, "run") as run, patch.object(tf, "inspect_archive") as verify:
            self.assertFalse(tf.archive_and_deliver("Mac", self.folder, "example.id", "EXAMPLETEA",
                                                     {}, "42.2", []))
        run.assert_called_once()
        self.assertIn("CODE_SIGN_STYLE=Manual", run.call_args.args)
        self.assertNotIn("-allowProvisioningUpdates", run.call_args.args)
        verify.assert_called_once()

    def test_failed_verification_blocks_upload(self):
        with patch.object(tf, "run") as run, patch.object(tf, "inspect_archive", side_effect=SystemExit("fail")):
            with self.assertRaises(SystemExit):
                tf.archive_and_deliver("Phone", self.folder, "example.id", "EXAMPLETEA",
                                       {}, "42.2", tf.apple_auth(FAKE, self.folder))
        run.assert_called_once()
        self.assertNotIn("-exportArchive", run.call_args.args)

    def test_untrusted_job_cannot_use_the_key(self):
        with patch.dict(os.environ, {personal.SECRET: "dummy", tf.API_SECRET: FAKE,
                                     "GITHUB_EVENT_NAME": "pull_request"}, clear=True), \
             patch.object(tf, "run") as run, self.assertRaises(SystemExit):
            tf.publish("Phone")
        run.assert_not_called()

    def test_private_material_removed_before_invoking_tools(self):
        env = {"GITHUB_RUN_NUMBER": "42", "GITHUB_RUN_ATTEMPT": "2", tf.API_SECRET: FAKE,
               "GITHUB_STEP_SUMMARY": str(self.folder / "summary"), "RUNNER_TEMP": str(self.folder)}
        def inspect(*args, **kwargs):
            self.assertNotIn(tf.API_SECRET, os.environ)
            return b"testFlightInternalTestingOnly app-store-connect"
        with patch.dict(os.environ, env, clear=True), patch.object(tf, "signing_input", return_value={}), \
             patch("subprocess.check_output", side_effect=inspect), \
             patch.object(tf, "provisioned_identity", return_value=nullcontext(("app.id", "team", {}))), \
             patch.object(tf.build_status, "confirm", return_value="testing") as confirm, \
             patch.object(tf, "archive_and_deliver", return_value="0.3.0") as deliver:
            tf.publish("Mac")
        confirm.assert_called_once_with("Mac", "0.3.0", "42.2", FAKE)
        log = str(self.printed.call_args_list)
        self.assertIn("VALID and IN_BETA_TESTING", log)
        self.assertNotIn("EXAMPLE123", log)
        self.assertFalse(deliver.call_args.args[-1][-1].exists())
        self.assertNotIn("EXAMPLE123", (self.folder / "summary").read_text())
