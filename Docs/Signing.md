# Personal builds from GitHub Actions

This optional setup signs both apps and both widgets for your registered devices. You can use the local Xcode builds immediately. The cloud workflow uses one Apple Development identity and four device profiles. It cannot renew them, add devices, submit to the App Store or notarize the Mac app. Keep your Apple Account password, verification codes, API keys and Fastmail tokens out of GitHub and chat.

## 1. Run once from Xcode

Use a paid [Apple Developer Program](https://developer.apple.com/programs/enroll/) membership, current Xcode and [GitHub CLI](https://cli.github.com/) on your Mac. Sign into Xcode with your Apple Account. Connect and pair the iPhone, unlock it and enable Developer Mode if prompted. Run these commands in Terminal. If you already cloned the project and configured `Config/Local.xcconfig`, keep those identifiers and open the existing project.

```sh
gh auth login --hostname github.com
gh repo clone dpinney/InboxRelay
cd InboxRelay
python3 Tools/Signing/personal.py configure
open InboxRelay.xcodeproj
```

The prompt takes your ten-character [Team ID](https://developer.apple.com/account/#/membership). It writes a local, ignored configuration and prints the four bundle IDs. In Xcode use automatic signing for the same paid team on all targets. Run **InboxRelayPhone** on your iPhone and **InboxRelayMac** on My Mac. Resolve any registration or capability prompts first. The [local install guide](../README.md#install-a-personal-build) covers widget setup.

## 2. Gather five files on your Mac

Create a private folder outside the checkout, for example `mkdir -m 700 ~/InboxRelaySigning`. Keep it off shared drives.

1. In **Xcode → Settings → Accounts**, select your team, open **Manage Certificates**, Control-click the Apple Development certificate and export **one** password-protected `.p12` to that folder. Use a strong unique export password. The file contains the private key. Prefer a dedicated development identity if you also sign other apps.
2. In [Apple Developer → Profiles](https://developer.apple.com/account/resources/profiles/list), use **+** to [generate and download](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/) these four profiles into the same folder. Select the exact App IDs Xcode registered, the same exported certificate and the relevant device. Use the development choices below. File names do not matter.

| Target | Profile | Bundle ID | Device |
| --- | --- | --- | --- |
| InboxRelayPhone | iOS App Development | Base ID | Your iPhone |
| InboxRelayPhoneWidget | iOS App Development | Base ID + `.widget` | Your iPhone |
| InboxRelayMac | Mac App Development | Base ID + `.mac` | Your Mac |
| InboxRelayMacWidget | Mac App Development | Base ID + `.mac.widget` | Your Mac |

The runner uses Xcode manual provisioning. Xcode-managed profiles from your local apps can fail in manual mode. These downloads let the runner sign without an Apple login or App Store Connect API key. The project supplies the iCloud Key-Value Storage and Keychain entitlements, including the Mac host’s separate archive group.

## 3. Set up the protected environment

Review [the workflow](../.github/workflows/personal.yml) and [setup script](../Tools/Signing/personal.py) before trusting them with your development identity. Run from the project root as the owner of the personal GitHub repository.

```sh
python3 Tools/Signing/personal.py setup ~/InboxRelaySigning
```

Enter your export password at the hidden prompt. Check that the printed destination is your repository before confirming. The script validates all four profiles, checks that the certificate matches, and creates or checks the **apple-signing** environment. It restricts deployments to `main` and requires your approval. The owner can approve their own runs. The script pipes seven values directly to `gh secret set --env` — the identity, its password, four profiles and a randomly generated artifact key. It keeps the key locally under `~/Library/Application Support/InboxRelay/Signing/`. Secure the original export or remove it from the staging folder.

A job you approve can use your signing key. Check the exact commit and workflow before every approval, including any project build scripts or package changes. Avoid debug logging. Ordinary pushes and pull requests only use the unsigned workflow.

## 4. Build and install updates

1. Check that the ordinary Swift workflow passed on the commit. Open [Personal Apple build](https://github.com/dpinney/InboxRelay/actions/workflows/personal.yml), select **Run workflow** on **main**, then open the run and approve **apple-signing** under **Review deployments**.
2. Once green, copy the numeric run ID from the URL after `/runs/`. Within one day, connect your unlocked phone and run the following on the setup Mac. Substitute your run ID and paired device name or identifier.

   ```sh
   xcrun devicectl list devices
   python3 Tools/Signing/personal.py fetch 12345678 "My iPhone"
   ```

3. The script downloads the encrypted artifact, authenticates it against the repository, commit and run, and verifies both apps and their extensions. It opens the output folder in Finder and installs the phone app when you provide the device name. Quit InboxRelay on the Mac, drag **InboxRelayMac.app** into Applications, replace the previous copy and reopen it. Preserve your settings by keeping the same bundle IDs and team.

Omit the device argument to verify and unpack only. To retry phone installation from the open folder, run `xcrun devicectl device install app --device "My iPhone" ` followed by the path to **InboxRelayPhone.app**. You can drag the app into Terminal to insert the path.

## Scope and troubleshooting

- **Public repository.** Profiles contain device identifiers. The runner uploads only a CryptoKit AES-GCM encrypted archive with one-day retention. Keep both decrypted apps private. Build output and signer details are suppressed on the public runner.
- **Checks.** `python3 Tools/Signing/personal.py test` verifies the four Xcode profile mappings and encrypted round trip with synthetic data on a Mac. A real signed build and launch still require the credentials and devices above.
- **Setup fails.** Use one exported Apple Development identity with the private key, two `.mobileprovision` files and two `.provisionprofile` files. If a preexisting environment lacks protection, set the owner as sole required reviewer, allow self-review and permit only the selected branch `main` in [environment settings](https://github.com/dpinney/InboxRelay/settings/environments). Rerun setup after any partial secret upload.
- **A build fails.** For identity or profile errors, check expiry, devices, App IDs, iCloud capability and certificate selection. To see full Xcode errors privately, select the same manual profiles in a separate local checkout and build Release. Never paste decoded profiles or raw signing logs into a public issue.
- **Renewal.** Before the first certificate or profile expires, after replacing devices or after changing capabilities, regenerate the affected files and rerun setup. Keep existing identifiers. If the artifact key is lost, run setup on the new Mac and trigger a new build. To retire signing, remove the environment secrets and revoke a compromised identity in Apple Developer.

See [Apple device provisioning](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices), [GitHub signing on macOS](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications) and [GitHub environment protection](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments).
