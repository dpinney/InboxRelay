"""Only fixtures, no network calls or real credentials."""
import base64
import json
import subprocess
import unittest
from unittest.mock import patch

import build_status as status


def sample(platform="IOS", version="0.3.0", number="42.1", state="VALID", internal="IN_BETA_TESTING", expired=False):
    return {
        "data": [{"attributes": {"processingState": state, "version": number, "expired": expired},
                  "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "one"}},
                                    "buildBetaDetail": {"data": {"type": "buildBetaDetails", "id": "two"}}}}],
        "included": [{"id": "one", "type": "preReleaseVersions",
                      "attributes": {"platform": platform, "version": version}},
                     {"id": "two", "type": "buildBetaDetails", "attributes": {"internalBuildState": internal}}],
    }


class BuildStatusTests(unittest.TestCase):
    def test_exact_platform_build_and_release(self):
        for platform, tag in (("Phone", "IOS"), ("Mac", "MAC_OS")):
            def classify(reply):
                return status.classify(reply, platform, "0.3.0", "42.1")
            self.assertEqual(classify(sample(platform=tag)), "testing")
            self.assertEqual(classify(sample(platform=tag, expired=True)), "attention")
            self.assertEqual(classify(sample(platform=tag, state="INVALID")), "attention")
            for reply in [sample(platform="TV_OS"), sample(platform=tag, version="0.2.0"),
                          sample(platform=tag, number="41.2"), sample(platform=tag, state="PROCESSING"),
                          sample(platform=tag, internal="READY_FOR_BETA_TESTING"), None, {"data": []}]:
                self.assertEqual(classify(reply), "pending")

    def test_read_only_query_and_scoped_token(self):
        with patch.object(status.subprocess, "run") as run, patch.object(status.http.client, "HTTPSConnection") as conn:
            run.return_value = subprocess.CompletedProcess([], 0, stdout=base64.b64encode(b"sample"))
            client = conn.return_value
            client.getresponse.return_value.status = 302
            self.assertEqual(status.lookup("Phone", "42.1", "KEY\nISSUER\nFAKE_PEM"), {})
            conn.assert_called_once_with("api.appstoreconnect.apple.com", timeout=20)
            client.request.assert_called_once()
            method, path = client.request.call_args.args
            self.assertEqual(method, "GET")
            self.assertTrue(path.startswith("/v1/builds?filter%5Bapp%5D=" + status.APPS["Phone"][0]))
            token = client.request.call_args.kwargs["headers"]["Authorization"]
            claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
            self.assertEqual(len(claims["scope"]), 1)
            self.assertIn("filter[version]=42.1", claims["scope"][0])
            self.assertNotIn("FAKE_PEM", token + str(run.call_args.args))
            client.close.assert_called_once()

    def test_wait_bounded_and_no_false_confirmation(self):
        with patch.object(status, "lookup", side_effect=[None, sample()]), patch.object(status.time, "sleep"):
            self.assertEqual(status.confirm("Phone", "0.3.0", "42.1", "fake"), "testing")
        with patch.object(status, "lookup", return_value=None), patch.object(status.time, "monotonic", side_effect=[0, 500]):
            self.assertEqual(status.confirm("Phone", "0.3.0", "42.1", "fake"), "pending")
        with patch.object(status, "lookup", side_effect=ValueError("invalid reply")):
            self.assertEqual(status.confirm("Phone", "0.3.0", "42.1", "fake"), "unavailable")
