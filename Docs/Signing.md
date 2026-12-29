# Automatic signing on GitHub

**GitHub compiles both apps and their widgets on every push to main. You can skip the local app build.** A green check means the build passed. For a device-ready build, look for the encrypted **personal-1** artifact in [Actions](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml). The standalone Mac ZIP leaves out the widget.

One **INBOXRELAY_SIGNING** environment secret enables Apple development signing on GitHub’s Mac runners. After tests and both Release builds pass, the [Swift workflow](../.github/workflows/swift.yml) signs the Mac and iPhone apps and their widgets on an owner push to `main`. Pull requests never run the signing job. After adding the secret you can also [run Swift manually](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml) on `main`.

You can set this up in your browser without GitHub CLI. Keep your Apple login, Fastmail tokens and App Store Connect keys out of GitHub. Never share the generated bundle in chat, issues, screenshots or source files.

## 1. Register the devices and App IDs once

If you already ran `configure`, **keep your existing settings**. From the InboxRelay directory, update your checkout with `git pull --ff-only`. If you need a new copy, run `git clone https://github.com/dpinney/InboxRelay.git` and then `cd InboxRelay`.

Use a paid [Apple Developer Program membership](https://developer.apple.com/programs/enroll/). Keep Xcode installed on the setup Mac for its signing and device tools. To print the four bundle IDs, run this command in the checkout.

```sh
python3 Tools/Signing/personal.py configure
```

If prompted, enter just the ten-character [Team ID](https://developer.apple.com/account/#/membership). The script keeps your identifiers in the ignored `Config/Local.xcconfig`. It does not register anything with Apple.

1. In [Apple Developer → Devices](https://developer.apple.com/account/resources/devices/list), [register](https://developer.apple.com/help/account/devices/register-a-single-device) your iPhone and Mac if missing. On Apple silicon, use the **Provisioning UDID** in System Information → Hardware. For the iPhone, connect it to the Mac, select it in Finder and click the serial number to reveal the UDID.
2. In [Identifiers](https://developer.apple.com/account/resources/identifiers/list), [register each missing explicit App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id) using the corresponding bundle ID printed above. Enable iCloud Key-Value Storage for all four. Reuse existing matching IDs and device registrations.

## 2. Gather one development identity and four profiles

Create a private folder outside the checkout and off shared drives.

```sh
mkdir -p -m 700 ~/InboxRelaySigning
```

1. In **Xcode → Settings → Apple Accounts**, sign in, select your team and open **Manage Certificates**. If needed, use **+ → Apple Development** to create an identity. Control-click the Apple Development identity and export one password-protected `.p12` to that folder. This file includes a private key. Prefer a dedicated development identity and use a strong, unique export password.
2. In [Apple Developer → Profiles](https://developer.apple.com/account/resources/profiles/list), use **+** to [create and download](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/) four development profiles. Select the exact App IDs from step 1, the same exported certificate and your registered device. Place the files alongside the `.p12`. File names don’t matter.

| App ID | Development profile | Device |
| --- | --- | --- |
| Base ID | iOS App Development | iPhone |
| Base ID + `.widget` | iOS App Development | iPhone |
| Base ID + `.mac` | Mac App Development | Mac |
| Base ID + `.mac.widget` | Mac App Development | Mac |

The runner uses manual provisioning. It needs two `.mobileprovision` and two `.provisionprofile` files. Xcode-managed profiles can fail in manual mode. Enable iCloud Key-Value Storage for each identifier if prompted. The Mac host has a second Keychain group for the archive token.

## 3. Add one environment secret

1. Open [apple-signing](https://github.com/dpinney/InboxRelay/settings/environments/32557946717/edit). Confirm **1 branch and 0 tags allowed**, with only `main` listed. Under **Environment secrets**, click **Add environment secret**. Use the name `INBOXRELAY_SIGNING`. Keep the form open in your browser on this Mac.
2. Run the command below in the updated project. Enter the export password at the hidden prompt. Press Return when ready to paste.

   ```sh
   python3 Tools/Signing/personal.py copy ~/InboxRelaySigning
   ```

3. Wait for **Copied**. Paste once into the GitHub **Secret** field and save. The helper uses a local-only clipboard, requests exclusion from history and clears its value after two minutes if left running. Clipboard utilities can ignore these hints. Disable history before copying, or use the direct upload option below. Copy harmless text after saving to clear the clipboard immediately.
4. Click **Run workflow → main** in [Actions → Swift](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml) for the first build. Adding a secret alone does not launch a build. Subsequent owner pushes sign automatically.

**Optional direct upload.** If GitHub CLI is authenticated as the repository owner, use `python3 Tools/Signing/personal.py setup ~/InboxRelaySigning` instead of the clipboard steps. It checks the repository and branch rule, then pipes the same value to GitHub without using your clipboard.

The value includes the signing identity, export password, four profiles and a random download key. Compression and encoding do not protect the bundle. Treat it as a private key. The Mac keeps the download key under `~/Library/Application Support/InboxRelay/Signing/`. Keep the original export safe or remove the staging files after setup.

## 4. Install a build

Open the successful run in [Actions](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml). Download the **personal-1** artifact under the run summary within one day. The number increases on reruns. The MailCard artifact is only a screenshot. On the setup Mac, connect your unlocked phone and use its device name or identifier from `xcrun devicectl list devices`.

```sh
python3 Tools/Signing/personal.py install ~/Downloads/personal-1.zip "My iPhone"
```

Use the downloaded file’s actual path. If Safari unzipped the download, use the enclosed `InboxRelay.sealed` file. With an authenticated GitHub CLI you can instead run `python3 Tools/Signing/personal.py fetch RUN_ID "My iPhone"` with the numeric run ID from the URL.

The helper authenticates the encrypted download against its repository, run, attempt and commit, verifies all signatures and entitlements, and opens the output folder in Finder. The optional device name installs the phone build. Quit InboxRelay on the Mac, replace **InboxRelayMac.app** in Applications and reopen it. Keep the same bundle IDs and team when updating. See [widget setup](../README.md#set-up-the-widgets) and [archive setup](Archive.md).

## Trust and renewal

- Adding this secret authorizes automatic signing without a per-build approval. Review code before it reaches `main`, especially workflows, scripts, dependencies and Xcode build phases. Anyone who can modify trusted workflows on `main` could misuse the credential. Limit write access. You can add required reviewers in the environment if you want approval on every run.
- Only the signing step receives the secret. The disposable Mac runner builds the tested revision, checks signatures and embedded profiles, then uploads a CryptoKit AES-GCM encrypted archive. The signed apps contain device identifiers. Keep decrypted copies private.
- An ordinary push with no secret runs unsigned checks and reports that signing is unconfigured. Manual signing without the secret fails explicitly. A damaged bundle fails the job. If the compressed value exceeds GitHub’s 48 KB limit, use one certificate and limit each profile to the necessary device.
- Replace the secret after certificate or profile expiry, device changes or capability changes. If you lose the download key, generate a new bundle on your Mac and rebuild. Remove the secret to stop signing. Revoke a compromised certificate in Apple Developer. Development signing alone does not notarize the Mac app or publish to the App Store. For automatic installation and updates, configure [internal TestFlight delivery](TestFlight.md).

See [Apple device provisioning](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices), [GitHub signing on macOS](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications) and [environment protection](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments).
