"""Personal Xcode builds. Run from the repository root on a Mac. See Docs/Signing.md."""
import base64
from contextlib import contextmanager
from datetime import datetime, timezone
import getpass
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import ssl
import subprocess
import sys
import tempfile
import uuid

ENVIRONMENT = "apple-signing"
CONFIG = Path("Config/Local.xcconfig")
SUPPORT = Path.home() / "Library/Application Support/InboxRelay/Signing"
TARGETS = {"Phone": "", "PhoneWidget": ".widget", "Mac": ".mac", "MacWidget": ".mac.widget"}
PROFILE = "RELAY_PROFILE_"
OUTPUT = "InboxRelay.sealed"


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def run(*args, data=None, quiet=False):
    # Capture subprocess output. Build logs can include certificate names, IDs and paths.
    result = subprocess.run(args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        if not quiet and os.getenv("GITHUB_ACTIONS") != "true":
            print(result.stderr.decode(errors="replace").strip(), file=sys.stderr)
        raise SystemExit(f"{args[0]} failed. Check the current step in Docs/Signing.md.")
    return result.stdout


def configure():
    require(not CONFIG.exists(), "Keep your existing Config/Local.xcconfig.")
    team = input("Apple Developer Team ID (10 characters) > ").strip()
    require(re.fullmatch("[A-Z0-9]{10}", team), "Invalid team ID.")
    base = "app.inboxrelay.personal" + team.lower()
    with CONFIG.open("x") as file:
        file.write(f"DEVELOPMENT_TEAM = {team}\nRELAY_BASE_ID = {base}\n")
    print("Run InboxRelayPhone and InboxRelayMac on your devices with automatic signing.")
    print("Then create development profiles for the following identifiers.")
    for target, suffix in TARGETS.items():
        print(f"  InboxRelay{target}  {base}{suffix}")


def parse_profiles(raw):
    # Both Xcode and the destination OS independently enforce the signed profiles.
    profiles = {}
    for content in raw:
        profile = plistlib.loads(run("security", "cms", "-D", "-i", content))
        ent = profile["Entitlements"]
        app = ent.get("application-identifier") or ent["com.apple.application-identifier"]
        bundle = app.split(".", 1)[1]
        require(re.fullmatch(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+", bundle),
                "Profiles require explicit app IDs.")
        require(profile["ExpirationDate"].replace(tzinfo=timezone.utc) > datetime.now(timezone.utc),
                "Renew expired profiles before building.")
        require(not profile.get("IsXcodeManaged") and profile.get("ProvisionedDevices"),
                "Use manually created development profiles for your devices.")
        require(ent.get("com.apple.developer.ubiquity-kvstore-identifier"),
                "Enable iCloud Key-Value Storage on all four App IDs and regenerate profiles.")
        profiles[bundle] = (profile, content.read_bytes())
    require(len(profiles) == 4, "Select four distinct profiles.")
    base = min(profiles, key=len)
    require(set(profiles) == {base + suffix for suffix in TARGETS.values()},
            "Expected the base app, .widget, .mac and .mac.widget profiles.")
    matched = {name: profiles[base + suffix] for name, suffix in TARGETS.items()}
    team = matched["Phone"][0]["TeamIdentifier"][0]
    require(re.fullmatch("[A-Z0-9]{10}", team) and
            all(p["TeamIdentifier"] == [team] for p, _ in matched.values()),
            "All four profiles must belong to the same team.")
    for name in ("Phone", "Mac"):
        app, widget = matched[name][0], matched[name + "Widget"][0]
        require(set(app["ProvisionedDevices"]).intersection(widget["ProvisionedDevices"]),
                f"The {name} and its widget need a common registered device.")
    return base, team, matched


def github(*args, data=None):
    return run("gh", *args, data=data)


def api(path, method="GET", body=None):
    args = ["api", path, "--method", method]
    if body is not None:
        return json.loads(github(*args, "--input", "-", data=json.dumps(body).encode()))
    return json.loads(github(*args))


def owned_repo():
    owner = api("user")
    repo = owner["login"] + "/InboxRelay"
    details = api("repos/" + repo)
    require(details["owner"]["id"] == owner["id"] and details["permissions"]["admin"],
            "Log in as the personal repository owner.")
    return repo, owner["id"]


def protect(repo, owner):
    root = f"repos/{repo}/environments"
    path = root + "/" + ENVIRONMENT
    policies = path + "/deployment-branch-policies"
    existing = api(root + "?per_page=100")
    require(existing["total_count"] <= 100, "Please verify the environment configuration manually.")
    if ENVIRONMENT not in {entry["name"].lower() for entry in existing["environments"]}:
        api(path, "PUT", {"reviewers": [{"type": "User", "id": owner}],
                           "prevent_self_review": False,
                           "deployment_branch_policy": {"protected_branches": False,
                                                        "custom_branch_policies": True}})
        api(policies, "POST", {"name": "main", "type": "branch"})
    environment = api(path)
    rules = [rule for rule in environment["protection_rules"] if rule["type"] == "required_reviewers"]
    require(len(rules) == 1 and len(rules[0]["reviewers"]) == 1 and
            rules[0]["reviewers"][0]["type"] == "User" and
            rules[0]["reviewers"][0]["reviewer"]["id"] == owner and
            not rules[0].get("prevent_self_review") and
            (environment.get("deployment_branch_policy") or {}).get("custom_branch_policies"),
            "Require the owner alone as reviewer and select deployment branches in apple-signing.")
    listing = api(policies)
    require(listing["total_count"] == 1 and listing["branch_policies"][0]["name"] == "main"
            and listing["branch_policies"][0].get("type", "branch") == "branch",
            "Allow only the main branch in apple-signing.")


def setup(folder):
    folder = folder.expanduser().resolve()
    require(Path.cwd().resolve() not in (folder, *folder.parents), "Use a folder outside this checkout.")
    p12 = list(folder.glob("*.p12"))
    profiles = list(folder.glob("*.mobileprovision")) + list(folder.glob("*.provisionprofile"))
    require(len(p12) == 1 and len(profiles) == 4, "Select one .p12 and four profiles in a single folder.")
    base, team, matched = parse_profiles(profiles)
    local = dict(re.findall(r"(?m)^\s*(DEVELOPMENT_TEAM|RELAY_BASE_ID)\s*=\s*([A-Za-z0-9.-]+)", CONFIG.read_text()))
    require(local == {"DEVELOPMENT_TEAM": team, "RELAY_BASE_ID": base},
            "Check the team and identifier in Config/Local.xcconfig.")
    password = getpass.getpass("Exported .p12 password (hidden) > ").encode()
    require(password and b"\x00" not in password, "Use a password-protected export.")
    certs = run("/usr/bin/openssl", "pkcs12", "-in", p12[0], "-clcerts", "-nokeys",
                "-passin", "stdin", data=password + b"\n").decode()
    leaves = re.findall("-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", certs, re.S)
    require(len(leaves) == 1 and "Apple Development:" in certs,
            "Export only one Apple Development identity from Xcode.")
    leaf = ssl.PEM_cert_to_DER_cert(leaves[0])
    require(all(leaf in profile["DeveloperCertificates"] for profile, _ in matched.values()),
            "Select the same Apple Development certificate in every profile.")
    expires = min(p["ExpirationDate"] for p, _ in matched.values())
    repo, owner = owned_repo()
    print(f"Target https://github.com/{repo} · {ENVIRONMENT} · {base}")
    print(f"Earliest profile expiry {expires.date()} UTC. The certificate may expire sooner.")
    print("This creates or checks the protected environment and replaces its seven InboxRelay secrets.")
    require(input(f"Type {repo} to continue > ").strip() == repo, "Canceled.")
    protect(repo, owner)
    keyfile = SUPPORT / repo / "artifact.key"
    keyfile.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not keyfile.exists():
        with keyfile.open("xb") as file:
            file.write(secrets.token_bytes(32))
    key = keyfile.read_bytes()
    require(len(key) == 32 and keyfile.stat().st_mode & 0o077 == 0, "Check local artifact key permissions.")
    values = {PROFILE + name.upper(): raw for name, (_, raw) in matched.items()}
    values.update(RELAY_ARTIFACT_KEY=key, RELAY_SIGNING_P12=p12[0].read_bytes(),
                  RELAY_SIGNING_PASSWORD=password)
    require(all(len(base64.b64encode(v)) <= 48 * 1024 for v in values.values()),
            "GitHub secret too large. Use one development identity and the minimum set of devices.")
    for name, value in values.items():
        github("secret", "set", name, "--repo", repo, "--env", ENVIRONMENT, data=base64.b64encode(value))
    print(f"Ready. Review main, then visit https://github.com/{repo}/actions/workflows/personal.yml")


def settings(base, team, matched):
    return ["RELAY_BASE_ID=" + base, "DEVELOPMENT_TEAM=" + team,
            "CODE_SIGN_STYLE=Manual", "CODE_SIGN_IDENTITY=Apple Development",
            "PROVISIONING_PROFILE_SPECIFIER=$(RELAY_$(TARGET_NAME))"] + [
                f"RELAY_InboxRelay{target}=" + str(uuid.UUID(profile["UUID"])).upper()
                for target, (profile, _) in matched.items()
            ]


def transform(operation, src, dest, key, context):
    require(len(key) == 32, "Invalid artifact key.")
    run("xcrun", "swift", "Tools/Signing/Artifact.swift", operation, src, dest, context, data=key)


def context(repo, run_id, attempt, sha):
    return f"{repo}/{run_id}/{attempt}/{sha}"


def test():
    sample = {target: ({"UUID": str(uuid.uuid4()).upper()}, b"") for target in TARGETS}
    base, team = "example.personal.relay", "TEST123456"
    flags = settings(base, team, sample)
    require(all(f"RELAY_InboxRelay{k}={p['UUID']}" in flags for k, (p, _) in sample.items()),
            "Invalid target mappings.")
    if sys.platform != "darwin":
        print("Target mappings checked. Xcode and CryptoKit checks require macOS.")
        return
    for target, suffix in TARGETS.items():
        print("Checking", target, flush=True)
        name = "InboxRelay" + target
        sdk = "macosx" if target.startswith("Mac") else "iphoneos"
        rows = json.loads(run("xcodebuild", "-project", "InboxRelay.xcodeproj",
                              "-target", name, "-sdk", sdk, "-configuration", "Release",
                              "-showBuildSettings", "-json", *flags))
        values = next(row["buildSettings"] for row in rows if row["target"] == name)
        require(values["PRODUCT_BUNDLE_IDENTIFIER"] == base + suffix and
                values["PROVISIONING_PROFILE_SPECIFIER"] == sample[target][0]["UUID"],
                "Wrong target profile or bundle ID.")
    with tempfile.TemporaryDirectory() as temporary:
        src, sealed, result = [Path(temporary) / name for name in ("sample", "sealed", "result")]
        # Check the entitlement extraction command against an ad hoc local
        # executable before it is used with an owner's identity. No Apple login.
        tool = Path(temporary) / "sample-tool"
        sample_ent = Path(temporary) / "sample.plist"
        group = team + "." + base + ".shared"
        sample_ent.write_bytes(plistlib.dumps({"keychain-access-groups": [group]}))
        run("xcrun", "swiftc", "Tools/Signing/Artifact.swift", "-o", tool)
        run("codesign", "--force", "--sign", "-", "--entitlements", sample_ent, tool)
        run("codesign", "--verify", "--strict", tool)
        require(entitlements(tool)["keychain-access-groups"] == [group], "Signed group mismatch.")
        print("Ad hoc signature and entitlement extraction verified.", flush=True)
        src.write_bytes(secrets.token_bytes(4096))
        key = secrets.token_bytes(32)
        transform("seal", src, sealed, key, "test")
        transform("open", sealed, result, key, "test")
        require(src.read_bytes() == result.read_bytes(), "Invalid round trip.")
        try:
            transform("open", sealed, result.with_suffix(".wrong"), key, "other")
        except SystemExit:
            print("All four targets, encrypted round trip and rejection of a different run verified.")
            return
        raise SystemExit("Run mismatch accepted.")


@contextmanager
def signing_keychain(folder, identity, password):
    keychain = folder / "signing.keychain-db"
    bundle = folder / "identity.p12"
    code = secrets.token_hex(32)
    run("security", "create-keychain", "-p", code, keychain)
    try:
        bundle.write_bytes(identity)
        run("security", "set-keychain-settings", "-lut", "1800", keychain)
        run("security", "unlock-keychain", "-p", code, keychain)
        run("security", "import", bundle, "-k", keychain, "-P", password,
            "-f", "pkcs12", "-T", "/usr/bin/codesign")
        bundle.unlink()
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:",
            "-s", "-k", code, keychain)
        run("security", "list-keychains", "-d", "user", "-s", keychain)
        identities = run("security", "find-identity", "-v", "-p", "codesigning", keychain)
        require(identities.count(b'"Apple Development:') == 1,
                "Expected one valid Apple Development identity.")
        yield
    finally:
        run("security", "delete-keychain", keychain)


def entitlements(target):
    return plistlib.loads(run("codesign", "--display", "--entitlements", "-", "--xml", target))


def verify(app, platform):
    # Require the same mailbox group on host and extension, plus the archive group only
    # on the Mac host. Check the actual code signatures, including after unpacking.
    shared = None
    plugins = app / "Contents/PlugIns" if platform == "Mac" else app / "PlugIns"
    widget = plugins / f"InboxRelay{platform}Widget.appex"
    for target in (widget, app):
        run("codesign", "--verify", "--strict", target)
        profile = "Contents/embedded.provisionprofile" if platform == "Mac" else "embedded.mobileprovision"
        require((target / profile).is_file(), f"Missing {platform} profile.")
        ent = entitlements(target)
        groups = ent["keychain-access-groups"]
        team = ent["com.apple.developer.team-identifier"]
        kvs = ent["com.apple.developer.ubiquity-kvstore-identifier"]
        require(kvs.startswith(team + ".") and groups[0].endswith("." + kvs.split(".", 1)[1] + ".shared"),
                "Check the iCloud and Keychain groups.")
        shared = shared or groups[0]
        expected = [shared]
        if platform == "Mac" and target == app:
            expected.append(shared[:-len(".shared")] + ".mac.archive")
        require(groups == expected, f"Check {platform} Keychain access groups.")
    return kvs


def build():
    env = os.environ
    require(env.get("GITHUB_ACTIONS") == "true" and env.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and env.get("GITHUB_REF") == "refs/heads/main" and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch",
            "Build runs only on a hosted GitHub runner from main.")
    output = Path(env["RUNNER_TEMP"])

    def secret(name):
        value = env.pop(name, "")
        require(value, "Complete apple-signing setup before dispatch.")
        return base64.b64decode(value, validate=True)

    # No subprocess inherits any of the signing secrets.
    identity = secret("RELAY_SIGNING_P12")
    password = secret("RELAY_SIGNING_PASSWORD")
    key = secret("RELAY_ARTIFACT_KEY")
    profiles = {name: secret(PROFILE + name.upper()) for name in TARGETS}
    binding = context(env["GITHUB_REPOSITORY"], env["GITHUB_RUN_ID"],
                      env["GITHUB_RUN_ATTEMPT"], env["GITHUB_SHA"])
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        folder = Path(tmp)
        sources = []
        print("Validating profiles", flush=True)
        for name, content in profiles.items():
            file = folder / name
            file.write_bytes(content)
            sources.append(file)
        base, team, matched = parse_profiles(sources)
        flags = settings(base, team, matched)
        location = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
        location.mkdir(parents=True, exist_ok=True)
        installed = []
        package = folder / "InboxRelay"
        package.mkdir()
        try:
            for name, (profile, content) in matched.items():
                suffix = ".mobileprovision" if name.startswith("Phone") else ".provisionprofile"
                file = location / (str(uuid.UUID(profile["UUID"])).upper() + suffix)
                with file.open("xb") as handle:
                    installed.append(file)
                    handle.write(content)
            print("Importing the development identity", flush=True)
            with signing_keychain(folder, identity, password):
                stores = set()
                for platform, sdk, directory in (("Phone", "iOS", "Release-iphoneos"), ("Mac", "macOS", "Release")):
                    print(f"Building signed {platform} app and widget", flush=True)
                    name = "InboxRelay" + platform
                    derived = folder / ("Derived" + platform)
                    run("xcodebuild", "-project", "InboxRelay.xcodeproj", "-scheme", name,
                        "-destination", "generic/platform=" + sdk, "-configuration", "Release",
                        "-derivedDataPath", derived, *flags, "CURRENT_PROJECT_VERSION=" + env["GITHUB_RUN_NUMBER"],
                        "build")
                    bundle = name + ".app"
                    run("ditto", derived / "Build/Products" / directory / bundle, package / bundle)
                    stores.add(verify(package / bundle, platform))
                require(stores == {team + "." + base}, "Check iCloud configuration on both platforms.")
        finally:
            for file in installed:
                file.unlink(missing_ok=True)
        print("Encrypting both apps", flush=True)
        archive = folder / "signed.zip"
        run("ditto", "-c", "-k", package, archive)
        transform("seal", archive, output / OUTPUT, key, binding)


def fetch(run_id, device=None):
    require(run_id.isdecimal(), "Use the numeric Actions run ID from its URL.")
    repo, _ = owned_repo()
    info = api(f"repos/{repo}/actions/runs/{run_id}")
    require(info["path"] == ".github/workflows/personal.yml" and info["conclusion"] == "success"
            and info["head_branch"] == "main" and info["event"] == "workflow_dispatch",
            "Choose a successful Personal Apple build from main.")
    attempt = str(info["run_attempt"])
    binding = context(repo, run_id, attempt, info["head_sha"])
    key = (SUPPORT / repo / "artifact.key").read_bytes()
    destination = SUPPORT / repo / f"{run_id}-{attempt}"
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        github("run", "download", run_id, "--repo", repo, "--name", "personal-" + attempt, "--dir", folder)
        transform("open", folder / OUTPUT, folder / "signed.zip", key, binding)
        destination.mkdir(exist_ok=False)
        run("ditto", "-x", "-k", folder / "signed.zip", destination)
        for platform in ("Phone", "Mac"):
            verify(destination / f"InboxRelay{platform}.app", platform)
    print("Verified both apps from", info["head_sha"], "in", destination)
    run("open", destination)
    if device:
        run("xcrun", "devicectl", "device", "install", "app", "--device", device, destination / "InboxRelayPhone.app")
        print("Installed on the paired iPhone.")


def main(command="", *args):
    os.umask(0o077)
    os.environ["GH_HOST"] = "github.com"
    os.environ.pop("GH_DEBUG", None)
    if command == "configure" and not args:
        configure()
    elif command == "setup" and len(args) == 1:
        setup(Path(args[0]))
    elif command == "test" and not args:
        test()
    elif command == "build" and not args:
        try:
            build()
        except Exception:
            # Keep decoded profile data and process arguments out of public logs.
            raise SystemExit("Signing failed. Check the last completed step in Docs/Signing.md.") from None
    elif command == "fetch" and len(args) in (1, 2):
        fetch(*args)
    else:
        raise SystemExit("Use configure, setup FOLDER, test, or fetch RUN_ID [DEVICE]. See Docs/Signing.md.")


if __name__ == "__main__":
    main(*sys.argv[1:])
