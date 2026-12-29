"""Synthetic tests only. No Keychain, user data, Apple or GitHub calls."""
from contextlib import nullcontext, redirect_stdout
from io import StringIO
import os
from pathlib import Path
import secrets
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import uuid
import zipfile

import personal as signer


class SigningTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.folder = Path(scratch.name)
        self.values = {name: secrets.token_bytes(32) for name in signer.KEYS}
        self.raw = signer.encode_secret(self.values)
        self.env = {
            "GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted",
            "GITHUB_REPOSITORY": signer.REPO, "GITHUB_REF": "refs/heads/main",
            "GITHUB_WORKFLOW_REF": f"{signer.REPO}/{signer.WORKFLOW}@refs/heads/main",
            "GITHUB_EVENT_NAME": "push", "GITHUB_ACTOR": "dpinney",
            "GITHUB_TRIGGERING_ACTOR": "dpinney", "GITHUB_RUN_ID": "42", "GITHUB_RUN_NUMBER": "17",
            "GITHUB_RUN_ATTEMPT": "2", "GITHUB_SHA": "a" * 40, "RUNNER_TEMP": str(self.folder),
            "GITHUB_OUTPUT": str(self.folder / "outputs"), "GITHUB_STEP_SUMMARY": str(self.folder / "summary"),
            signer.SECRET: self.raw.decode()
        }

    def test_public_build_diagnostics_are_fixed_messages(self):
        details = b'CodeSign /private/Example.appex\nApple Development: PRIVATE\nPRIVATE: errSecInternalComponent'
        self.assertEqual(signer.build_diagnostic(details), "Keychain or certificate trust failure. CodeSign widget")
        self.assertEqual(signer.build_diagnostic(b'error: PRIVATE unknown'), "No recognized failure category")
        with patch.dict(os.environ, self.env, clear=True), patch("subprocess.run") as process:
            process.return_value.returncode = 65
            process.return_value.stdout = b"error: No profile for PRIVATE TEAM"
            process.return_value.stderr = b"PRIVATE KEY"
            with self.assertRaises(SystemExit) as failure:
                signer.run("xcodebuild")
            self.assertEqual(str(failure.exception), "xcodebuild failed (65). No matching profile.")

    def test_bundle_and_trusted_context(self):
        for event in ("push", "workflow_dispatch"):
            env = dict(self.env, GITHUB_EVENT_NAME=event)
            self.assertEqual(signer.signing_input(env), self.values)
            self.assertNotIn(signer.SECRET, env)

    def test_reject_untrusted_jobs_and_reruns(self):
        for name, value in [
            ("GITHUB_EVENT_NAME", "pull_request"), ("GITHUB_EVENT_NAME", "pull_request_target"),
            ("GITHUB_REF", "refs/tags/main"), ("GITHUB_REF", "refs/heads/feature"),
            ("GITHUB_REPOSITORY", "other/InboxRelay"), ("GITHUB_WORKFLOW_REF", "other"),
            ("GITHUB_ACTOR", "another"), ("GITHUB_TRIGGERING_ACTOR", "another"),
            ("RUNNER_ENVIRONMENT", "self-hosted")
        ]:
            with self.subTest(name=name, value=value), self.assertRaises(SystemExit):
                signer.signing_input({**self.env, name: value})

    def test_unconfigured_push_is_explicitly_unsigned(self):
        self.env[signer.SECRET] = ""
        with patch.dict(os.environ, self.env, clear=True), redirect_stdout(StringIO()):
            signer.build()
        summary = (self.folder / "summary").read_text()
        self.assertIn("Unsigned build only", summary)
        self.assertIn("Apple signing skipped", summary)
        self.assertIn("Docs/Signing.md", summary)
        self.assertFalse((self.folder / "outputs").exists())
        self.assertFalse((self.folder / signer.OUTPUT).exists())
        with self.assertRaises(SystemExit):
            signer.signing_input(dict(self.env, GITHUB_EVENT_NAME="workflow_dispatch"))

    def test_reject_damaged_and_oversized_bundles(self):
        for malformed in (self.raw[:-4], self.raw + b"AAAA", b"invalid", b"", b"0" * 49153):
            with self.assertRaises(SystemExit):
                signer.decode_secret(malformed)
        with self.assertRaises(SystemExit):
            signer.encode_secret(dict(self.values, RELAY_SIGNING_P12=secrets.token_bytes(50_000)))

    def test_configure_keeps_existing_identity(self):
        path = self.folder / "Local.xcconfig"
        output = StringIO()
        with patch.object(signer, "CONFIG", path), redirect_stdout(output):
            with patch("builtins.input", return_value="python3 tools"), self.assertRaises(SystemExit):
                signer.configure()
            self.assertFalse(path.exists())
            with patch("builtins.input", return_value="TEAM123456"):
                signer.configure()
            first = path.read_bytes()
            signer.configure()
            self.assertEqual(path.read_bytes(), first)
        self.assertIn("GitHub builds both apps", output.getvalue())
        for suffix in signer.TARGETS.values():
            self.assertIn(f"app.inboxrelay.personalteam123456{suffix}\n", output.getvalue())

    def test_single_secret_and_mac_only_copy_no_cli_required(self):
        source = self.folder / "certs"
        source.mkdir()
        (source / "sample.p12").write_bytes(self.values["RELAY_SIGNING_P12"])
        for i in range(4):
            (source / f"{i}.mobileprovision").touch()
        from datetime import datetime
        ids = ("test.app", "TEST123456")
        matched = {target: ({"DeveloperCertificates": [b"abc"], "ExpirationDate": datetime(2030,1,1)},
                            b"test-profile") for target in signer.TARGETS}
        output = StringIO()
        with patch.object(signer, "local_ids", return_value=ids), \
             patch.object(signer, "parse_profiles", return_value=(*ids, matched)), \
             patch.object(signer, "SUPPORT", self.folder), patch.object(signer, "github") as gh, \
             patch.object(signer, "run", return_value=b"Apple Development:\n-----BEGIN CERTIFICATE-----\nYWJj\n-----END CERTIFICATE-----"), \
             patch("getpass.getpass", return_value="synthetic-export"), patch("builtins.input", return_value=""), \
             patch("subprocess.run") as helper, redirect_stdout(output):
            helper.return_value.returncode = 0
            old = os.umask(0o077)
            try:
                signer.setup(source, copy=True)
            finally:
                os.umask(old)
            gh.assert_not_called()
            value = helper.call_args.kwargs["input"]
            self.assertEqual(signer.decode_secret(value)["RELAY_SIGNING_PASSWORD"], b"synthetic-export")
            self.assertNotIn(value.decode(), output.getvalue())
            self.assertNotIn("synthetic-export", output.getvalue())

    def test_profile_selection_and_exact_uuid(self):
        ident = "12345678-1234-abcd-ABCD-123456789abc"
        matched = {"Mac": ({"UUID": ident, "Name": "$(inherited)"}, b"")}
        self.assertIn("RELAY_InboxRelayMac=" + ident, signer.settings("base", "team", matched))
        with self.assertRaises(SystemExit):
            signer.profile_uuid({"UUID": "{" + ident + "}"})

    def test_runner_stages_and_validates_encrypted_download(self):
        profiles = {name: ({"UUID": str(uuid.uuid4()), "Name": "CI " + name}, b"fixture") for name in signer.TARGETS}
        projects = []

        def run(*args, **kwargs):
            self.assertNotIn(signer.SECRET, os.environ)
            if args[0] == "xcodebuild":
                projects.append(args[args.index("-scheme") + 1])
                self.assertFalse(any(str(arg).startswith("PROVISIONING_PROFILE_SPECIFIER=") for arg in args))
                for profile, _ in profiles.values():
                    expected = profile["UUID"] if len(projects) == 2 else profile["Name"]
                    self.assertTrue(any(str(arg).endswith("=" + expected) for arg in args))
                self.assertEqual(len(list(self.folder.rglob("*.mobileprovision"))), 4)
                if len(projects) == 1:
                    raise SystemExit("xcodebuild failed (65). No matching profile.")

        def transform(mode, source, result, key, binding):
            self.assertEqual(mode, "seal")
            self.assertEqual(key, self.values["RELAY_ARTIFACT_KEY"])
            result.write_bytes(b"synthetic-encrypted-file".ljust(128))

        with patch.dict(os.environ, self.env, clear=True), patch.object(Path, "home", return_value=self.folder), \
             patch.object(signer, "parse_profiles", return_value=("test.app", "TEST123456", profiles)), \
             patch.object(signer, "signing_keychain", return_value=nullcontext()), \
             patch.object(signer, "run", side_effect=run), patch.object(signer, "transform", side_effect=transform), \
             patch.object(signer, "verify", return_value="TEST123456.test.app"), redirect_stdout(StringIO()):
            signer.build()
        self.assertEqual(projects, ["InboxRelayPhone", "InboxRelayPhone", "InboxRelayMac"])
        self.assertEqual((self.folder / "outputs").read_text().strip(), "signed=true")
        self.assertEqual(list(self.folder.rglob("*.mobileprovision")), [])
        self.assertEqual(list(self.folder.rglob("*.provisionprofile")), [])
        sealed = self.folder / signer.OUTPUT
        wrapped = self.folder / "personal-2.zip"
        with zipfile.ZipFile(wrapped, "w") as archive:
            archive.write(sealed, signer.OUTPUT)
        binding = signer.context(signer.REPO, "42", "2", "a" * 40)
        self.assertEqual(signer.read_artifact(wrapped), signer.read_artifact(sealed, binding))
        with self.assertRaises(SystemExit):
            signer.read_artifact(wrapped, "wrong-commit")
        with zipfile.ZipFile(wrapped, "a") as archive:
            archive.writestr("other", "extra")
        with self.assertRaises(SystemExit):
            signer.read_artifact(wrapped)
