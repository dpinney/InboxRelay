"""Exercise Release in an unused, empty iPhone on an ephemeral GitHub runner."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time
import uuid


def simctl(*args, timeout=180):
    return subprocess.run(
        ["xcrun", "simctl", *args], text=True, stdout=subprocess.PIPE,
        check=True, timeout=timeout,
    ).stdout.strip()


def phone():
    # Use the clean hosted image's built-in phone. No devices on a local
    # machine, no user sessions, and no waiting for a new simulator to migrate.
    devices = json.loads(simctl("list", "devices", "available", "-j"))["devices"]
    choices = []
    for runtime, models in devices.items():
        match = re.search(r"\.iOS-(\d+(?:-\d+)*)$", runtime)
        if not match:
            continue
        version = tuple(map(int, match[1].split("-")))
        if version < (17,):
            continue
        for model in models:
            if model["name"].startswith("iPhone") and model["state"] == "Shutdown":
                choices.append((version, model["name"], str(uuid.UUID(model["udid"])).upper()))
    if not choices:
        raise SystemExit("Missing hosted iPhone simulator")
    newest = max(choice[0] for choice in choices)
    _, name, udid = min(choice for choice in choices if choice[0] == newest)
    print("Using", name, "on iOS", ".".join(map(str, newest)), flush=True)
    return udid


def smoke(app, udid, screenshot):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    bundle = info["CFBundleIdentifier"]
    if bundle != "local.inboxrelay.smoke" or "iPhoneSimulator" not in info["CFBundleSupportedPlatforms"]:
        raise SystemExit("Expected the isolated iPhone simulator build")
    simctl("bootstatus", udid, "-b", timeout=600)
    print("Simulator booted. Installing app and widget.", flush=True)
    simctl("install", udid, app, timeout=420)
    print("Install complete. Launching InboxRelay.", flush=True)
    output = simctl("launch", udid, bundle, timeout=480)
    match = re.search(rf"^{re.escape(bundle)}:\s*([1-9]\d*)\s*$", output, re.MULTILINE)
    if not match:
        raise SystemExit("Missing app PID in simctl launch result")
    time.sleep(10)
    simctl("io", udid, "screenshot", screenshot)
    # Reject zombies, unrelated processes, and crashes followed by a relaunch.
    process = subprocess.run(
        ["ps", "-ww", "-p", match[1], "-o", "state=", "-o", "comm="],
        stdout=subprocess.PIPE, text=True, timeout=30,
    )
    fields = process.stdout.strip().split(None, 1)
    if (process.returncode or len(fields) != 2 or fields[0].startswith("Z")
            or Path(fields[1]).name != info["CFBundleExecutable"]):
        raise SystemExit("InboxRelayPhone exited or crashed during launch")
    if not screenshot.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
        raise SystemExit("Missing iPhone screenshot")
    print("Release app launched and remained running on a clean iPhone simulator.")


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted"
            or any(os.environ.get(key) for key in ("INBOXRELAY_SIGNING", "INBOXRELAY_TESTFLIGHT"))):
        raise SystemExit("Run only in the unsigned hosted build job")
    udid = phone()
    root = Path(os.environ["RUNNER_TEMP"])
    with tempfile.TemporaryDirectory(dir=root) as derived:
        # Booting a fresh runtime competes with the Swift compiler on the
        # hosted Mac. Finish compilation before starting that simulator.
        print("Building Release for the iPhone simulator.", flush=True)
        subprocess.run([
            "xcodebuild", "-quiet", "-project", "InboxRelay.xcodeproj", "-scheme", "InboxRelayPhone",
            "-configuration", "Release", "-destination", "platform=iOS Simulator,id=" + udid,
            "-derivedDataPath", derived, "RELAY_BASE_ID=local.inboxrelay.smoke", "ONLY_ACTIVE_ARCH=YES",
            "COMPILER_INDEX_STORE_ENABLE=NO", "CODE_SIGN_IDENTITY=-", "build",
        ], check=True, timeout=900)
        print("Build complete. Starting the simulator.", flush=True)
        try:
            simctl("boot", udid)
            smoke(Path(derived) / "Build/Products/Release-iphonesimulator/InboxRelayPhone.app", udid,
                  root / "InboxRelayPhone.png")
        finally:
            # The entire VM is disposable. Preserve any original error.
            try:
                simctl("shutdown", udid, timeout=60)
            except (subprocess.SubprocessError, OSError):
                print("::warning::Simulator shutdown delayed on the temporary runner.")


if __name__ == "__main__":
    main()
