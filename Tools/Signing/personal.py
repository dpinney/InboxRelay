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
import shlex
import ssl
import subprocess
import sys
import tempfile
import uuid
import zipfile
import zlib

ENVIRONMENT = "apple-signing"
REPO = "dpinney/InboxRelay"
WORKFLOW = ".github/workflows/swift.yml"
SECRET = "INBOXRELAY_SIGNING"
CONFIG = Path("Config/Local.xcconfig")
SUPPORT = Path.home() / "Library/Application Support/InboxRelay/Signing"
TARGETS = {"Phone": "", "PhoneWidget": ".widget", "Mac": ".mac", "MacWidget": ".mac.widget"}
PROFILE = "RELAY_PROFILE_"
OUTPUT = "InboxRelay.sealed"
KEYS = {"RELAY_SIGNING_P12", "RELAY_SIGNING_PASSWORD", "RELAY_ARTIFACT_KEY"} | {
    PROFILE + name.upper() for name in TARGETS
}
SECRET_LIMIT = 48 * 1024


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def build_diagnostic(output):
    # Public logs may contain only fixed messages. Never echo process output,
    # even for an unknown error or a profile with a multiline name.
    failures = {
        "unable to build chain": "Missing certificate chain",
        "user interaction is not allowed": "Keychain interaction required",
        "errsecinternalcomponent": "Keychain or certificate trust failure",
        "no identity found": "Signing identity lookup failed",
        "resource fork": "Unexpected extended attributes",
        "no signing certificate": "Missing signing certificate",
        "doesn't include signing certificate": "Profile and certificate mismatch",
        "doesn't match the entitlements": "Entitlement mismatch",
        "doesn't support the": "Missing capability",
        "doesn't include the": "Missing profile entitlement",
        "doesn't match the bundle": "Profile and bundle ID mismatch",
        "conflicting provisioning settings": "Conflicting signing settings",
        "requires a provisioning profile": "Profile not selected",
        "no profiles for": "No matching profile",
        "no profile for": "No matching profile",
        "embedded binary": "Embedded widget validation failed",
        "entitlements file": "Entitlements file error",
        "requires a development team": "Missing team setting",
        "command codesign failed": "CodeSign command failed",
        "command swiftcompile failed": "Swift compile failure",
        "build input file cannot be found": "Missing build input",
    }
    lines = output.decode(errors="replace").lower().replace("’", "'").splitlines()
    issues = [line for line in lines if "error:" in line or "failed" in line
              or "errsec" in line or "unable to build chain" in line]
    report = "\n".join(issues)
    labels = [label for pattern, label in failures.items() if pattern in report]
    for target in TARGETS:
        if "in target 'inboxrelay" + target.lower() + "'" in report:
            labels.append(target)
    if "$(relay_" in report or "$(target_name)" in report:
        labels.append("Unresolved profile setting")
    if not labels and "provisioning profile" in report:
        labels.append("Provisioning profile error")
    stages = ("CodeSign", "ProcessProductPackaging", "ValidateEmbeddedBinary",
              "Validate", "SwiftCompile", "Ld", "CompileAssetCatalog", "ProcessInfoPlistFile")
    for line in reversed(lines):
        stage = next((s for s in stages if line.lstrip().startswith(s.lower() + " ")), None)
        if stage:
            labels.append(stage + (" widget" if ".appex" in line else " app"))
            break
    return ". ".join(dict.fromkeys(labels)) or "No recognized failure category"


def run(*args, data=None, quiet=False):
    # Capture subprocess output. Build logs can include certificate names, IDs and paths.
    # Keep the private temp directory at 0700, but let Xcode create normal
    # bundle permissions for the app and its embedded extension.
    options = {"umask": 0o022} if args[0] == "xcodebuild" and sys.version_info >= (3, 9) else {}
    result = subprocess.run(args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)
    if result.returncode:
        if args[0] == "xcodebuild" and os.getenv("GITHUB_ACTIONS") == "true":
            reason = build_diagnostic(result.stdout + b"\n" + result.stderr)
            raise SystemExit(f"xcodebuild failed ({result.returncode}). {reason}.")
        if not quiet and os.getenv("GITHUB_ACTIONS") != "true":
            print(result.stderr.decode(errors="replace").strip(), file=sys.stderr)
        raise SystemExit(f"{args[0]} failed. Check the current step in Docs/Signing.md.")
    return result.stdout


def local_ids():
    require(CONFIG.is_file(), "Run python3 Tools/Signing/personal.py configure first.")
    local = dict(re.findall(r"(?m)^\s*(DEVELOPMENT_TEAM|RELAY_BASE_ID)\s*=\s*([A-Za-z0-9.-]+)", CONFIG.read_text()))
    require(re.fullmatch("[A-Z0-9]{10}", local.get("DEVELOPMENT_TEAM", "")) and local.get("RELAY_BASE_ID"),
            "Check DEVELOPMENT_TEAM and RELAY_BASE_ID in Config/Local.xcconfig.")
    return local["RELAY_BASE_ID"], local["DEVELOPMENT_TEAM"]


def configure():
    if CONFIG.exists():
        base, _ = local_ids()
        print("Keeping your existing local signing settings.")
    else:
        team = input("Apple Developer Team ID (10 characters only) > ").strip().upper()
        require(re.fullmatch("[A-Z0-9]{10}", team),
                "Enter only the ten-character ID at this prompt. Run configure again.")
        base = "app.inboxrelay.personal" + team.lower()
        with CONFIG.open("x") as file:
            file.write(f"DEVELOPMENT_TEAM = {team}\nRELAY_BASE_ID = {base}\n")
    print("GitHub builds both apps and widgets. You can skip building them on your Mac.")
    print("Register your Mac and iPhone at https://developer.apple.com/account/resources/devices/list")
    print("Use these four explicit App IDs for the development profiles.")
    for target, suffix in TARGETS.items():
        print(f"  InboxRelay{target}  {base}{suffix}")
    print(f"Finish setup at https://github.com/{REPO}/blob/main/Docs/Signing.md")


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
    repo = REPO
    details = api("repos/" + repo)
    require(details["owner"]["id"] == owner["id"] and details["permissions"]["admin"],
            "Log in as the personal repository owner.")
    return repo, owner["id"]


def check_environment(repo):
    path = f"repos/{repo}/environments/{ENVIRONMENT}"
    environment = api(path)
    require((environment.get("deployment_branch_policy") or {}).get("custom_branch_policies"),
            "Restrict apple-signing deployments to the selected branch main.")
    listing = api(path + "/deployment-branch-policies")
    require(listing["total_count"] == 1 and listing["branch_policies"][0]["name"] == "main"
            and listing["branch_policies"][0].get("type") == "branch",
            "Allow only the main branch in apple-signing.")


def encode_secret(values):
    # Binary plist keeps binary profiles intact. Compress all four together
    # so repeated Apple certificate chains use little space. This is sensitive
    # data even though the value is opaque, and must never be printed.
    require(set(values) == KEYS and all(isinstance(v, bytes) and v for v in values.values())
            and len(values["RELAY_ARTIFACT_KEY"]) == 32, "Invalid signing inputs.")
    packed = plistlib.dumps(values, fmt=plistlib.FMT_BINARY)
    require(len(packed) <= 1024 * 1024, "Unexpectedly large signing files.")
    value = base64.b64encode(zlib.compress(packed, 9))
    require(len(value) <= SECRET_LIMIT,
            "Over GitHub’s secret limit. Use one development identity, one Mac and one iPhone.")
    return value


def decode_secret(value):
    require(0 < len(value) <= SECRET_LIMIT, "Invalid signing secret length.")
    try:
        stream = zlib.decompressobj()
        data = stream.decompress(base64.b64decode(value, validate=True), 1024 * 1024 + 1)
        if not stream.eof or stream.unused_data or len(data) > 1024 * 1024:
            raise ValueError
        values = plistlib.loads(data, fmt=plistlib.FMT_BINARY)
        if (not isinstance(values, dict) or set(values) != KEYS or
                not all(isinstance(v, bytes) and v for v in values.values()) or
                len(values["RELAY_ARTIFACT_KEY"]) != 32):
            raise ValueError
        return values
    except Exception:
        raise SystemExit("Invalid signing bundle. Generate it again on the setup Mac.") from None


def setup(folder, copy=False):
    expected = local_ids()
    folder = folder.expanduser().resolve()
    require(Path.cwd().resolve() not in (folder, *folder.parents), "Use a folder outside this checkout.")
    p12 = list(folder.glob("*.p12"))
    profiles = list(folder.glob("*.mobileprovision")) + list(folder.glob("*.provisionprofile"))
    require(len(p12) == 1 and len(profiles) == 4, "Select one .p12 and four profiles in a single folder.")
    base, team, matched = parse_profiles(profiles)
    require(expected == (base, team), "The profiles must match Config/Local.xcconfig.")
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
    repo = REPO
    if not copy:
        owned_repo()
        check_environment(repo)
    print(f"Target https://github.com/{repo} · {ENVIRONMENT} · {SECRET}")
    print(f"Earliest profile expiry {expires.date()} UTC. The certificate may expire sooner.")
    print("The bundle includes your development private key and password. Trusted main builds can sign automatically.")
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
    packed = encode_secret(values)
    if copy:
        print("In the apple-signing environment choose Add environment secret. Use the name above.")
        print("The value will be on this Mac’s clipboard for two minutes. Avoid clipboard history apps.")
        require(input("Press Return to copy, or type anything to cancel > ") == "", "Canceled.")
        # The value travels over stdin, never as an argument or console output.
        result = subprocess.run(["xcrun", "swift", "Tools/Signing/CopySecret.swift"], input=packed)
        require(result.returncode == 0, "Clipboard helper failed. Copy harmless text to clear the clipboard.")
        print("Clipboard cleared or replaced. Save the environment secret in GitHub.")
    else:
        require(input(f"Type {repo} to set the environment secret > ").strip() == repo, "Canceled.")
        github("secret", "set", SECRET, "--repo", repo, "--env", ENVIRONMENT, data=packed)
        print("Secret stored.")
    print(f"Build now or wait for the next main push. https://github.com/{repo}/actions/workflows/swift.yml")


def profile_uuid(profile):
    # Xcode uses the exact spelling supplied in the profile.
    value = profile["UUID"]
    require(str(uuid.UUID(value)) == value.lower(), "Unexpected profile UUID format.")
    return value


def settings(base, team, matched, by_name=True):
    # Release targets have separate specifiers. A single global specifier
    # can override the widget when signing an app and extension together.
    flags = ["RELAY_BASE_ID=" + base, "DEVELOPMENT_TEAM=" + team,
             "CODE_SIGN_STYLE=Manual", "CODE_SIGN_IDENTITY=Apple Development"]
    for target, (profile, _) in matched.items():
        value = profile_uuid(profile)
        name = profile.get("Name", "")
        if by_name and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ._():-]{0,180}", name):
            value = name
        flags.append(f"RELAY_InboxRelay{target}={value}")
    return flags


def transform(operation, src, dest, key, context):
    require(len(key) == 32, "Invalid artifact key.")
    run("xcrun", "swift", "Tools/Signing/Artifact.swift", operation, src, dest, context, data=key)


def context(repo, run_id, attempt, sha):
    return f"{repo}/{run_id}/{attempt}/{sha}"


def test():
    sample = {target: ({"UUID": str(uuid.uuid4()), "Name": "Development " + target}, b"") for target in TARGETS}
    base, team = "example.personal.relay", "TEST123456"
    flags = settings(base, team, sample)
    require(all(f"RELAY_InboxRelay{k}={p['Name']}" in flags for k, (p, _) in sample.items()),
            "Invalid target mappings.")
    if sys.platform != "darwin":
        print("Target mappings checked. Xcode and CryptoKit checks require macOS.")
        return
    run("xcrun", "swiftc", "-typecheck", "Tools/Signing/CopySecret.swift")
    for target, suffix in TARGETS.items():
        print("Checking", target, flush=True)
        name = "InboxRelay" + target
        sdk = "macosx" if target.startswith("Mac") else "iphoneos"
        rows = json.loads(run("xcodebuild", "-project", "InboxRelay.xcodeproj",
                              "-target", name, "-sdk", sdk, "-configuration", "Release",
                              "-showBuildSettings", "-json", *flags))
        values = next(row["buildSettings"] for row in rows if row["target"] == name)
        require(values["PRODUCT_BUNDLE_IDENTIFIER"] == base + suffix and
                values["PROVISIONING_PROFILE_SPECIFIER"] == sample[target][0]["Name"],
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
    previous = shlex.split(run("security", "list-keychains", "-d", "user").decode())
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
        # Keep the runner's existing intermediate certificates discoverable.
        run("security", "list-keychains", "-d", "user", "-s", keychain, *previous)
        run("security", "unlock-keychain", "-p", code, keychain)
        identities = run("security", "find-identity", "-v", "-p", "codesigning", keychain)
        require(identities.count(b'"Apple Development:') == 1,
                "Expected one valid Apple Development identity.")
        yield
    finally:
        try:
            run("security", "list-keychains", "-d", "user", "-s", *previous)
        finally:
            run("security", "delete-keychain", keychain)


def entitlements(target):
    return plistlib.loads(run("codesign", "--display", "--entitlements", "-", "--xml", target))


def verify(app, platform, matched=None):
    # Require the same mailbox group on host and extension, plus the archive group only
    # on the Mac host. Check the actual code signatures, including after unpacking.
    shared = None
    plugins = app / "Contents/PlugIns" if platform == "Mac" else app / "PlugIns"
    widget = plugins / f"InboxRelay{platform}Widget.appex"
    for target in (widget, app):
        run("codesign", "--verify", "--strict", target)
        profile = "Contents/embedded.provisionprofile" if platform == "Mac" else "embedded.mobileprovision"
        require((target / profile).is_file(), f"Missing {platform} profile.")
        if matched is not None:
            expected_profile = matched[platform + ("Widget" if target == widget else "")][1]
            require((target / profile).read_bytes() == expected_profile, "Wrong profile embedded by Xcode.")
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


def signing_input(env):
    raw = env.pop(SECRET, "")
    require(env.get("GITHUB_ACTIONS") == "true" and env.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and env.get("GITHUB_REPOSITORY") == REPO and env.get("GITHUB_REF") == "refs/heads/main"
            and env.get("GITHUB_WORKFLOW_REF") == f"{REPO}/{WORKFLOW}@refs/heads/main"
            and env.get("GITHUB_EVENT_NAME") in {"push", "workflow_dispatch"}
            and env.get("GITHUB_ACTOR") == env.get("GITHUB_TRIGGERING_ACTOR") == REPO.split("/")[0],
            "Signing requires the owner’s main build on a GitHub-hosted runner.")
    if not raw:
        require(env["GITHUB_EVENT_NAME"] == "push",
                "Add INBOXRELAY_SIGNING to the apple-signing environment first.")
        return None
    return decode_secret(raw)


@contextmanager
def provisioned_identity(folder, values, install_profiles=True):
    """Import a private development identity for a single trusted runner job."""
    identity = values["RELAY_SIGNING_P12"]
    password = values["RELAY_SIGNING_PASSWORD"]
    profiles = {name: values[PROFILE + name.upper()] for name in TARGETS}
    sources = []
    print("Validating profiles", flush=True)
    for name, content in profiles.items():
        file = folder / name
        file.write_bytes(content)
        sources.append(file)
    base, team, matched = parse_profiles(sources)
    locations = [Path.home() / "Library" / parent / "Provisioning Profiles"
                 for parent in ("Developer/Xcode/UserData", "MobileDevice")]
    installed = []
    try:
        for name, (profile, content) in matched.items() if install_profiles else ():
            suffix = ".mobileprovision" if name.startswith("Phone") else ".provisionprofile"
            supported = profile.get("Platform", [])
            platforms = {"iOS"} if name.startswith("Phone") else {"OSX", "macOS"}
            require(not supported or platforms.intersection(supported), f"Wrong profile platform for {name}.")
            for location in locations:
                location.mkdir(parents=True, exist_ok=True)
                file = location / (profile_uuid(profile) + suffix)
                with file.open("xb") as handle:
                    installed.append(file)
                    handle.write(content)
        print("Importing the development identity", flush=True)
        with signing_keychain(folder, identity, password):
            yield base, team, matched
    finally:
        for file in installed:
            file.unlink(missing_ok=True)


def build():
    env = os.environ
    values = signing_input(env)
    if values is None:
        message = "Unsigned build only. Signing is waiting for the INBOXRELAY_SIGNING environment secret."
        print("::notice title=Apple signing skipped::" + message)
        with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
            print("## Apple signing skipped\n", file=summary)
            print(message, file=summary)
            print("\nBoth widget bundles require Apple signing before installation. "
                  "The standalone Mac app has no widget. "
                  f"[Set up signing on GitHub](https://github.com/{REPO}/blob/main/Docs/Signing.md).",
                  file=summary)
        return
    # No subprocess inherits the signing secret.
    output = Path(env["RUNNER_TEMP"])
    key = values["RELAY_ARTIFACT_KEY"]
    binding = context(REPO, env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"], env["GITHUB_SHA"])
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        folder = Path(tmp)
        package = folder / "InboxRelay"
        package.mkdir()
        with provisioned_identity(folder, values) as (base, team, matched):
            stores = set()
            for platform, sdk, directory in (("Phone", "iOS", "Release-iphoneos"), ("Mac", "macOS", "Release")):
                print(f"Building signed {platform} app and widget", flush=True)
                name = "InboxRelay" + platform
                derived = folder / ("Derived" + platform)
                for by_name in (True, False):
                    flags = settings(base, team, matched, by_name=by_name)
                    try:
                        run("xcodebuild", "-project", "InboxRelay.xcodeproj", "-scheme", name,
                            "-destination", "generic/platform=" + sdk, "-configuration", "Release",
                            "-derivedDataPath", derived, *flags, "CURRENT_PROJECT_VERSION=" + env["GITHUB_RUN_NUMBER"],
                            "build")
                        break
                    except SystemExit as error:
                        if not by_name or "No matching profile" not in str(error):
                            raise
                        print("Profile name lookup failed. Retrying with original UUIDs.", flush=True)
                bundle = name + ".app"
                run("ditto", derived / "Build/Products" / directory / bundle, package / bundle)
                stores.add(verify(package / bundle, platform, matched))
            require(stores == {team + "." + base}, "Check iCloud configuration on both platforms.")
        print("Encrypting both apps", flush=True)
        archive = folder / "signed.zip"
        run("ditto", "-c", "-k", package, archive)
        sealed = folder / OUTPUT
        transform("seal", archive, sealed, key, binding)
        # The authenticated context is public so browser downloads work even
        # on a Mac without gh authentication. No signing details go in it.
        with (output / OUTPUT).open("xb") as f:
            f.write(binding.encode("ascii") + b"\n" + sealed.read_bytes())
    with open(env["GITHUB_OUTPUT"], "a") as result:
        print("signed=true", file=result)


def read_artifact(path, expected=None):
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            require(z.namelist() == [OUTPUT] and z.getinfo(OUTPUT).file_size <= 512 * 1024 * 1024,
                    "Choose the personal build ZIP from GitHub Actions.")
            data = z.read(OUTPUT)
    else:
        data = path.read_bytes()
    header, _, ciphertext = data.partition(b"\n")
    match = re.fullmatch(re.escape(REPO.encode()) + rb"/([0-9]{1,20})/([0-9]{1,10})/([a-f0-9]{40})", header)
    require(match and len(ciphertext) >= 28, "Invalid InboxRelay download.")
    binding = header.decode("ascii")
    require(expected is None or expected == binding, "Wrong run or commit.")
    return binding, ciphertext


def install(path, device=None, expected=None):
    binding, data = read_artifact(path.expanduser(), expected)
    _, run_id, attempt, sha = binding.rsplit("/", 3)
    key = (SUPPORT / REPO / "artifact.key").read_bytes()
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        sealed = folder / OUTPUT
        sealed.write_bytes(data)
        transform("open", sealed, folder / "signed.zip", key, binding)
        destination = Path(tempfile.mkdtemp(dir=SUPPORT / REPO, prefix=f"{run_id}-{attempt}-"))
        run("ditto", "-x", "-k", folder / "signed.zip", destination)
        base, team = local_ids()
        for platform in ("Phone", "Mac"):
            require(verify(destination / f"InboxRelay{platform}.app", platform) == team + "." + base,
                    "The signed app does not match your local team and app ID.")
    print("Verified both apps from", sha, "in", destination)
    run("open", destination)
    if device:
        run("xcrun", "devicectl", "device", "install", "app", "--device", device, destination / "InboxRelayPhone.app")
        print("Installed on the paired iPhone.")


def fetch(run_id, device=None):
    require(run_id.isdecimal(), "Use the numeric Actions run ID from its URL.")
    repo, _ = owned_repo()
    info = api(f"repos/{repo}/actions/runs/{run_id}")
    require(info["path"] == WORKFLOW and info["conclusion"] == "success"
            and info["head_branch"] == "main" and info["event"] in {"push", "workflow_dispatch"},
            "Choose a completed signed Swift build from main.")
    attempt = str(info["run_attempt"])
    binding = context(repo, run_id, attempt, info["head_sha"])
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        github("run", "download", run_id, "--repo", repo, "--name", "personal-" + attempt, "--dir", folder)
        install(folder / OUTPUT, device, expected=binding)


def main(command="", *args):
    os.umask(0o077)
    os.environ["GH_HOST"] = "github.com"
    os.environ.pop("GH_DEBUG", None)
    if command == "configure" and not args:
        configure()
    elif command in {"setup", "copy"} and len(args) == 1:
        setup(Path(args[0]), copy=command == "copy")
    elif command == "install" and len(args) in (1, 2):
        install(Path(args[0]), *args[1:])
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
        raise SystemExit("Use configure, copy FOLDER, setup FOLDER, test, install DOWNLOAD [DEVICE] or fetch RUN_ID [DEVICE]. See Docs/Signing.md.")


if __name__ == "__main__":
    main(*sys.argv[1:])
