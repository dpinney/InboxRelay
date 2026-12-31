"""Package only public, unprovisioned output from the unsigned build jobs."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time


def check(*args):
    subprocess.run(args, check=True)


def require(value, message):
    if not value:
        raise SystemExit(message)


def verify_binary(root, mac, expected_id, widget=False):
    content = root / "Contents" if mac else root
    info = plistlib.loads((content / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == expected_id, "Unexpected bundle ID in public build")
    binary = (content / "MacOS" if mac else content) / info["CFBundleExecutable"]
    require(binary.is_file() and os.access(binary, os.X_OK), "Missing or nonexecutable app binary")
    if widget:
        require(info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.widgetkit-extension",
                "Missing WidgetKit extension")
    check("file", binary)
    # Xcode 27 treats a second -verify_arch argument as another input file.
    archs = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split()
    required = {"arm64", "x86_64"} if mac else {"arm64"}
    missing = required.difference(archs)
    require(not missing, f"{binary.name} missing architecture(s): {', '.join(sorted(missing))}")
    return binary


def verify(app, mac, standalone, identifier):
    require(not any(p.name in {"_CodeSignature", "embedded.mobileprovision", "embedded.provisionprofile",
                               "Local.xcconfig"} or p.suffix in {".p12", ".p8", ".key", ".pem"}
                    for p in app.rglob("*") if not (standalone and p.name == "_CodeSignature")),
            "Unexpected signature, profile or private file in public output")
    binary = verify_binary(app, mac, identifier)
    extensions = list(app.rglob("*.appex"))
    if standalone:
        require(not extensions, "Standalone app should have no extensions")
        require(b"Standalone Mac build" in binary.read_bytes(), "Standalone compiler flag missing")
        check("codesign", "--verify", "--strict", "--verbose=2", app)
        details = subprocess.check_output(["codesign", "-dvv", app], stderr=subprocess.STDOUT)
        require(b"Signature=adhoc" in details and b"Authority=" not in details, "Expected an ad hoc signature")
    else:
        require(len(extensions) == 1, "Expected exactly one extension")
        verify_binary(extensions[0], mac, identifier + ".widget", widget=True)
    return binary


def launch_check(binary):
    # No account, data or permissions on this runner. Exercise normal app
    # startup after unpacking the exact ZIP that will be published.
    proc = subprocess.Popen([binary])
    try:
        time.sleep(7)
        require(proc.poll() is None, "Standalone app exited during launch")
        print("Standalone app launched and remained running on macOS.")
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=15)


def package(flavor):
    require(flavor in {"Mac", "Phone", "Standalone"}, "Unknown platform")
    standalone = flavor == "Standalone"
    mac = flavor != "Phone"
    platform = "Mac" if mac else "Phone"
    name = "InboxRelay" + platform
    temp = Path(os.environ["RUNNER_TEMP"])
    products = temp / "DerivedData/Build/Products"
    source = products / ("Release" if mac else "Release-iphoneos") / (name + ".app")
    require(source.is_dir(), "Release product missing")
    label = "InboxRelay-Mac-Standalone" if standalone else name + "-Unsigned"
    archive = temp / (label + ".zip")
    identifier = "local.inboxrelay.standalone.mac" if standalone else "local.inboxrelay.personal" + (".mac" if mac else "")
    with tempfile.TemporaryDirectory(dir=temp) as tmp:
        folder = Path(tmp)
        app = folder / ("InboxRelay Standalone.app" if standalone else source.name)
        check("ditto", source, app)
        if standalone:
            # This separate compile uses a memory-only vault. Never repurpose
            # the normal app or its signing identity for a public artifact.
            import shutil
            content = app / "Contents"
            shutil.rmtree(content / "PlugIns")
            path = content / "Info.plist"
            info = plistlib.loads(path.read_bytes())
            info.pop("CFBundleURLTypes", None)
            info.update(CFBundleName="InboxRelay Standalone", CFBundleDisplayName="InboxRelay Standalone")
            path.write_bytes(plistlib.dumps(info))
            check("codesign", "--force", "--sign", "-", "--options", "runtime", "--timestamp=none", app)
        verify(app, mac, standalone, identifier)
        check("ditto", "-c", "-k", "--keepParent", app, archive)
        restored = folder / "restored"
        check("ditto", "-x", "-k", archive, restored)
        executable = verify(restored / app.name, mac, standalone, identifier)
        if standalone:
            launch_check(executable)
        elif not mac and os.environ.get("GITHUB_ACTIONS") == "true":
            # The hardware build cannot run in Simulator. Exercise the same
            # Release sources with a disposable simulator and isolated ID.
            import smoke_phone
            smoke_phone.main()
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    print(f"{archive.name} SHA256 {digest}")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"**{archive.name}** · SHA-256 \x60{digest}\x60", file=summary)


if __name__ == "__main__":
    package(sys.argv[1])
