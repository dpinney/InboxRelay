"""CI-only cold launch of the Release app on a disposable, empty iPhone."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time
import uuid


def simctl(*args, timeout=60, check=True):
    return subprocess.run(
        ["xcrun", "simctl", *args], text=True, stdout=subprocess.PIPE,
        check=check, timeout=timeout,
    ).stdout.strip()


def phone_runtime():
    runtimes = json.loads(simctl("list", "runtimes", "--json"))["runtimes"]
    ios = [r for r in runtimes if r.get("isAvailable") and (".iOS-" in r["identifier"] or r.get("platform") == "iOS")]
    for runtime in sorted(ios, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
        if int(runtime["version"].split(".")[0]) < 17:
            continue
        for device in runtime.get("supportedDeviceTypes", []):
            if device.get("name", "").startswith("iPhone") or ".iPhone-" in device["identifier"]:
                return device["identifier"], runtime["identifier"]
    raise SystemExit("No available iOS 17+ simulator runtime with an iPhone device type")


def smoke(app, device, runtime):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    bundle = info["CFBundleIdentifier"]
    if bundle != "local.inboxrelay.smoke" or "iPhoneSimulator" not in info["CFBundleSupportedPlatforms"]:
        raise SystemExit("Expected the isolated iPhone simulator build")
    print(f"Creating disposable simulator: {device} on {runtime}", flush=True)
    udid = str(uuid.UUID(simctl("create", "InboxRelay CI", device, runtime))).upper()
    try:
        simctl("bootstatus", udid, "-b", timeout=420)
        # SpringBoard can finish booting before the installation service
        # is ready on a fresh runtime.
        print("Simulator booted. Installing app and widget.", flush=True)
        simctl("install", udid, app, timeout=300)
        print("Install complete. Launching InboxRelay.", flush=True)
        output = simctl("launch", udid, bundle, timeout=120)
        match = re.search(rf"^{re.escape(bundle)}:\s*([1-9]\d*)\s*$", output, re.MULTILINE)
        if not match:
            raise SystemExit(f"Missing app PID in simctl launch result: {output}")
        time.sleep(7)
        # Simulator processes are visible on the host. Check the original PID,
        # excluding zombies, unrelated apps, and a crash followed by a relaunch.
        process = subprocess.run(
            ["ps", "-ww", "-p", match[1], "-o", "state=", "-o", "comm="],
            stdout=subprocess.PIPE, text=True, timeout=10,
        )
        fields = process.stdout.strip().split(None, 1)
        if (process.returncode or len(fields) != 2 or fields[0].startswith("Z")
                or Path(fields[1]).name != info["CFBundleExecutable"]):
            raise SystemExit("InboxRelayPhone exited or crashed during launch")
        print("Release app launched and remained running on a fresh iPhone simulator.")
    finally:
        # The entire runner is disposable. Preserve any original failure
        # and still try deletion if CoreSimulator hangs during shutdown.
        for action in ("shutdown", "delete"):
            try:
                simctl(action, udid, timeout=45)
            except (subprocess.SubprocessError, OSError):
                print(f"::warning::Simulator {action} delayed on the temporary runner.")


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true" or any(
        os.environ.get(key) for key in ("INBOXRELAY_SIGNING", "INBOXRELAY_TESTFLIGHT")
    ):
        raise SystemExit("Run only in the unsigned GitHub Actions build job")
    device, runtime = phone_runtime()
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as derived:
        subprocess.run([
            "xcodebuild", "-quiet", "-project", "InboxRelay.xcodeproj", "-scheme", "InboxRelayPhone",
            "-configuration", "Release", "-destination", "generic/platform=iOS Simulator",
            "-derivedDataPath", derived, "RELAY_BASE_ID=local.inboxrelay.smoke",
            "CODE_SIGN_IDENTITY=-", "build",
        ], check=True, timeout=420)
        smoke(Path(derived) / "Build/Products/Release-iphonesimulator/InboxRelayPhone.app", device, runtime)


if __name__ == "__main__":
    main()
