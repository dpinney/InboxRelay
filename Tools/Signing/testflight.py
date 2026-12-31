"""Create one checked archive per platform. Upload only for internal TestFlight."""
import build_status
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from personal import (REPO, entitlements, provisioned_identity, require, run, settings,
                      signing_input, verify)

API_SECRET = "INBOXRELAY_TESTFLIGHT"
PLATFORMS = {"Phone": "iOS", "Mac": "macOS"}


def apple_auth(raw, folder):
    # Keep the original secret out of the environment and private key out of argv.
    lines = raw.strip().splitlines()
    require(len(lines) >= 5 and re.fullmatch(r"[A-Z0-9]{10}", lines[0])
            and re.fullmatch(r"(?i)[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", lines[1])
            and lines[2] == "-----BEGIN PRIVATE KEY-----"
            and lines[-1] == "-----END PRIVATE KEY-----"
            and all(re.fullmatch(r"[a-zA-Z0-9+/]+=*", line) for line in lines[3:-1]),
            "Invalid TestFlight secret. See Docs/TestFlight.md for the line order.")
    key = folder / ("AuthKey_" + lines[0] + ".p8")
    with key.open("x") as f:
        key.chmod(0o600)
        f.write("\n".join(lines[2:]) + "\n")
    return ["-allowProvisioningUpdates", "-authenticationKeyID", lines[0],
            "-authenticationKeyIssuerID", lines[1], "-authenticationKeyPath", key]


def export_options(team):
    return dict(method="app-store-connect", destination="upload", teamID=team,
                signingStyle="automatic", testFlightInternalTestingOnly=True,
                manageAppVersionAndBuildNumber=False, uploadSymbols=True)


def inspect_archive(archive, platform, base, team, number, profiles):
    mac = platform == "Mac"
    app = archive / "Products/Applications" / ("InboxRelay" + platform + ".app")
    require(verify(app, platform, profiles) == team + "." + base, "Unexpected iCloud store.")
    root = app / "Contents" if mac else app
    widget = root / "PlugIns" / ("InboxRelay" + platform + "Widget.appex")
    bundle_id = base + (".mac" if mac else "")
    version = None
    for target, expected in ((app, bundle_id), (widget, bundle_id + ".widget")):
        content = target / "Contents" if mac else target
        info = plistlib.loads((content / "Info.plist").read_bytes())
        require(info.get("CFBundleIdentifier") == expected and info.get("CFBundleVersion") == number,
                "Check archived bundle IDs and build numbers.")
        if target == app:
            version = info["CFBundleShortVersionString"]
        require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version) and info["CFBundleShortVersionString"] == version,
                "Check app and widget versions.")
        executable = (content / "MacOS" if mac else content) / info["CFBundleExecutable"]
        require("arm64" in run("xcrun", "lipo", "-archs", executable).decode().split(),
                "Missing arm64 in the signed app or widget.")
        if target == app:
            if not mac:
                require((content / "InboxRelay Mail.shortcut").read_bytes() ==
                        Path("Apple/InboxRelay Mail.shortcut").read_bytes(), "Missing or changed Mail shortcut.")
            require(info.get("ITSAppUsesNonExemptEncryption") is False, "Check encryption metadata.")
        if mac:
            rights = entitlements(target)
            require(rights.get("com.apple.security.app-sandbox") and
                    rights.get("com.apple.security.network.client"), "Missing Mac sandbox or network right.")
            require(bool(rights.get("com.apple.security.personal-information.addressbook")) == (target == app)
                    and bool(info.get("NSContactsUsageDescription")) == (target == app),
                    "Contact lookup must be scoped to the Mac app.")
            if target == app:
                require(rights.get("com.apple.security.files.user-selected.read-only") and
                        rights.get("com.apple.security.files.bookmarks.app-scope") and
                        not rights.get("com.apple.security.files.user-selected.read-write"),
                        "Check read-only folder access.")
    privacy = (root / "Resources" if mac else root) / "PrivacyInfo.xcprivacy"
    require(plistlib.loads(privacy.read_bytes()) == plistlib.loads(Path("Config/PrivacyInfo.xcprivacy").read_bytes()),
            "Missing or unexpected privacy manifest.")
    return version


def archive_and_deliver(platform, folder, base, team, matched, number, auth):
    sdk = PLATFORMS[platform]
    name = "InboxRelay" + platform
    archive = folder / (name + ".xcarchive")
    args = ["xcodebuild", "-project", "InboxRelay.xcodeproj", "-scheme", name,
            "-destination", "generic/platform=" + sdk, "-configuration", "Release",
            "-derivedDataPath", folder / "Derived", "-archivePath", archive,
            "CURRENT_PROJECT_VERSION=" + number, "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) INBOXRELAY_TESTFLIGHT"]
    if platform == "Mac":
        args += ["RELAY_MAC_ENTITLEMENTS=Config/MacTestFlight.entitlements", "RELAY_MAC_SANDBOX=YES"]
    print(f"Archiving {sdk} build {number} with its widget.", flush=True)
    if auth:
        # Manual archives cannot switch to automatic distribution signing.
        # Reuse our development identity. Xcode handles distribution profiles
        # and Apple's cloud signing key during export.
        run(*args, *auth, "RELAY_BASE_ID=" + base, "DEVELOPMENT_TEAM=" + team,
            "CODE_SIGN_STYLE=Automatic", "PROVISIONING_PROFILE_SPECIFIER=", "PROVISIONING_PROFILE=", "archive")
    else:
        # The setup check has no App Store credentials or provisioning updates.
        try:
            run(*args, *settings(base, team, matched), "archive")
        except SystemExit as error:
            if "No matching profile" not in str(error):
                raise
            run(*args, *settings(base, team, matched, by_name=False), "archive")
    version = inspect_archive(archive, platform, base, team, number, None if auth else matched)
    print(f"Verified {sdk} archive, app and widget signatures, entitlements and metadata.", flush=True)
    if not auth:
        return False
    options = folder / "ExportOptions.plist"
    options.write_bytes(plistlib.dumps(export_options(team)))
    print(f"Uploading {sdk} build {number} for internal TestFlight.", flush=True)
    run("xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", folder / "Export",
        "-exportOptionsPlist", options, *auth)
    return version


def publish(platform):
    env = os.environ
    raw = env.pop(API_SECRET, "").strip()
    values = signing_input(env)
    require(platform in PLATFORMS, "Unknown TestFlight platform.")
    if values is None:
        require(not raw, "TestFlight also needs the development signing secret.")
        print("::notice::TestFlight skipped. Development signing is not configured.")
        return
    number = env["GITHUB_RUN_NUMBER"] + "." + env["GITHUB_RUN_ATTEMPT"]
    require(re.fullmatch(r"[1-9]\d{0,3}\.[1-9]\d?", number), "Check the TestFlight version number.")
    # Test on the selected Xcode before trusting it to enforce internal-only uploads.

    help_text = subprocess.check_output(["xcodebuild", "-help"], stderr=subprocess.STDOUT)
    require(b"testFlightInternalTestingOnly" in help_text and b"app-store-connect" in help_text,
            "Selected Xcode does not advertise internal TestFlight upload.")
    with tempfile.TemporaryDirectory(dir=env["RUNNER_TEMP"]) as tmp:
        folder = Path(tmp)
        auth = apple_auth(raw, folder) if raw else []
        with provisioned_identity(folder, values, install_profiles=not auth) as (base, team, matched):
            version = archive_and_deliver(platform, folder, base, team, matched, number, auth)
    if version:
        print("Upload completed. Checking internal TestFlight status.", flush=True)
        state = build_status.confirm(platform, version, number, raw)
        require(state != "attention", "Apple flagged this build. Inspect App Store Connect before another upload.")
        if state == "testing":
            message = f"Apple confirmed {platform} {version} ({number}) VALID and IN_BETA_TESTING."
        else:
            message = "Upload completed. Internal distribution unconfirmed. Check App Store Connect."
            print("::warning::" + message)
    else:
        message = ("Archive verified with development signing. No upload. "
                   f"Set {API_SECRET} in apple-signing to enable internal TestFlight delivery.")
    print("::notice::" + message)
    with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### {PLATFORMS[platform]} · TestFlight {number}\n\n{message}\n", file=summary)
        print(f"[Setup instructions](https://github.com/{REPO}/blob/main/Docs/TestFlight.md)", file=summary)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        publish(sys.argv[1])
    except Exception:
        # Never expose API keys, signing IDs, device lists or raw Xcode messages.
        raise SystemExit("TestFlight failed. Check the last completed stage in Docs/TestFlight.md.") from None
