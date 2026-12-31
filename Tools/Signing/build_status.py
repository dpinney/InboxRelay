"""Read the state of the uploaded build only. Never retry an upload."""
import base64
import http.client
import json
import subprocess
import time
from urllib.parse import urlencode

APPS = {"Phone": ("6853813442", "IOS"), "Mac": ("6853813756", "MAC_OS")}
ROUTE = "/v1/builds"


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def lookup(platform, number, raw):
    app, _ = APPS[platform]
    query = {"filter[app]": app, "filter[version]": number, "include": "preReleaseVersion,buildBetaDetail",
             "fields[builds]": "version,processingState,expired,preReleaseVersion,buildBetaDetail",
             "fields[preReleaseVersions]": "version,platform", "fields[buildBetaDetails]": "internalBuildState"}
    scope = "GET " + ROUTE + "?" + "&".join(k + "=" + v for k, v in query.items())
    key_id, issuer, *pem = raw.splitlines()
    now = int(time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    claims = {"iss": issuer, "iat": now - 5, "exp": now + 120, "aud": "appstoreconnect-v1", "scope": [scope]}
    body = ".".join(encode(json.dumps(part).encode()) for part in (header, claims))
    result = subprocess.run(["xcrun", "swift", "Tools/Signing/BuildStatus.swift"],
                            input="\n".join([body, *pem]).encode(), capture_output=True, timeout=45, check=True)
    jwt = body + "." + encode(base64.b64decode(result.stdout.strip(), validate=True))
    # HTTPSConnection sends a single GET and does not follow redirects.
    client = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=20)
    try:
        client.request("GET", ROUTE + "?" + urlencode(query), headers={"Authorization": "Bearer " + jwt})
        response = client.getresponse()
        if response.status == 429 or 500 <= response.status < 600:
            return None
        if response.status != 200:
            return {}
        return json.loads(response.read(512 * 1024))
    finally:
        client.close()


def classify(reply, platform, version, number):
    if reply is None:
        return "pending"
    if not isinstance(reply.get("data"), list):
        return "unavailable"
    included = {(item["type"], item["id"]): item.get("attributes", {}) for item in reply.get("included", [])}
    for item in reply["data"]:
        attributes = item["attributes"]
        if attributes["version"] != number:
            continue

        def related(key, kind):
            ref = item.get("relationships", {}).get(key, {}).get("data")
            return included.get((kind, ref["id"]), {}) if ref and ref["type"] == kind else {}

        release = related("preReleaseVersion", "preReleaseVersions")
        if release.get("platform") != APPS[platform][1] or release.get("version") != version:
            continue
        state = attributes.get("processingState")
        internal = related("buildBetaDetail", "buildBetaDetails").get("internalBuildState")
        if attributes.get("expired") or state in {"INVALID", "FAILED"} or internal in {
                "EXPIRED", "MISSING_EXPORT_COMPLIANCE", "PROCESSING_EXCEPTION"}:
            return "attention"
        if state == "VALID" and attributes.get("expired") is False and internal == "IN_BETA_TESTING":
            return "testing"
    return "pending"


def confirm(platform, version, number, raw):
    deadline = time.monotonic() + 480
    while True:
        try:
            state = classify(lookup(platform, number, raw), platform, version, number)
        except (OSError, http.client.HTTPException):
            state = "pending"
        except Exception:
            # Responses, auth parameters and subprocess diagnostics stay private.
            state = "unavailable"
        if state != "pending" or time.monotonic() >= deadline:
            return state
        time.sleep(20)
