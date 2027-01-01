# InboxRelay

[![Swift tests and Apple builds](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml/badge.svg)](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml)

InboxRelay shows Fastmail counts and Apple Mail’s Remind Me on iPhone and Mac. Pick a small, medium or large widget. The medium widget starts with Drafts, Inbox and Remind Me, plus an unread badge. The Mac can share its reminder count through iCloud and archive synced texts, calls and available voicemail transcripts to Fastmail.

![Small, medium and large InboxRelay widgets in light and dark mode](Docs/MailWidgets.png)

*Sample counts rendered by SwiftUI on macOS.*

**Install in TestFlight.** Choose **InboxRelay** on iPhone (iOS 17+) and **InboxRelay for Mac** on macOS 14+. Both run independently and have their own widget. The native Mac build includes Apple silicon and Intel code. It also runs the menu bar, local history reader and Mail automation.

**Personal development build.** [Set up signing and install](Docs/Signing.md) · [Preview the archive and switch over](Docs/Archive.md)

The archive is off by default. Use the local preview while your old relay is still running. Only one writer should be active after switching. The signing checks and archive tests run with synthetic data. Real device permissions, sync, widget taps and a live Fastmail import need a check on your devices.

## Download a build

For a new deployment, [configure internal TestFlight delivery](Docs/TestFlight.md) with separate app records. Existing testers can update in TestFlight on either device.

Sign in to GitHub in your browser and open the latest successful main run under [Actions → Swift](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml?query=branch%3Amain). Under **Artifacts**, choose a ZIP. GitHub keeps the following downloads for 30 days.

- **InboxRelay-Mac-Standalone.zip** runs on macOS 14+ for Apple silicon and Intel. Unzip and open **InboxRelay Standalone.app** to try mail counts and the Mac archive. It has an ad hoc signature and no Apple notarization, so macOS may block it. Tokens stay in memory and archiving stops on quit. This edition has no widget, iCloud sync or login item.
- **InboxRelayMac-Unsigned.zip** and **InboxRelayPhone-Unsigned.zip** contain the full compiled apps with WidgetKit extensions. They require Apple signing and provisioning for use on your devices. The iPhone ZIP cannot be installed directly.

For your own installable builds, [set up GitHub signing](Docs/Signing.md). The signing job publishes a separate encrypted artifact when configured.

## Where the numbers come from

| Indicator | Source | Behavior |
| --- | --- | --- |
| Drafts and Inbox | Fastmail JMAP on each device | Message counts for the primary account. No sender, subject or body is requested. |
| Unread | Drafts and Inbox | Counts each unread message once, excluding messages with the seen or draft flag. A reminder can refer to the same message, so the three large counts should never be summed. |
| Flagged (optional) | Fastmail on each device | Distinct messages with the flagged keyword across the primary account. This can include mail outside Inbox. |
| Remind Me | Apple Mail’s local index on one Mac | Includes all locally indexed accounts. No access to the iPhone Mail store is needed. The phone sees a count, timestamp and completeness flag when sharing is enabled. |

Opening the app checks Fastmail when the last sample is at least a minute old. While the Mail screen stays active, the app refreshes after 15 minutes even without a widget. Pull down on iPhone, press ⌘R on Mac or use Refresh to check now. If a request fails, the card keeps the last successful reading and its time.

The two time stamps are independent. A dash means unavailable. A partial result has incomplete metadata. Stale means that the sample is at least an hour old. A partial zero never replaces a previously verified reading. WidgetKit chooses the actual refresh cadence. The widget requests updates after 15 minutes.

## Install a personal build

For **GitHub builds**, follow [signing and installation](Docs/Signing.md), then go straight to [setting up the widgets](#set-up-the-widgets). Steps 1–3 below are only for building locally.

### Optional local build

Use Xcode with support for your phone, a paid Apple Developer team, iOS 17 or newer and macOS 14 or newer. Use the same iCloud account on both devices for reminder sync. No personal account credentials belong in the checkout.

1. Download or clone this repository. Create a file named `Config/Local.xcconfig` next to `Signing.xcconfig`. The repository ignores this local override. Replace both example values.

   ```xcconfig
   DEVELOPMENT_TEAM = YOURTEAMID
   RELAY_BASE_ID = com.example.youruniqueinboxrelay
   ```

2. Open `InboxRelay.xcodeproj`. Sign in under Xcode settings. Use automatic signing and the same development team for all four targets. The project defines the shared Keychain group and iCloud key-value store. If automatic signing reports a capability error, check provisioning for all four identifiers. The iPhone app uses the base identifier, the other targets add `.widget`, `.mac` and `.mac.widget`.
3. Run **InboxRelayMac** on My Mac and **InboxRelayPhone** on the paired iPhone. Enable Developer Mode on the phone if prompted. Personal development builds must be renewed before their provisioning profiles expire.

For local Mac development after signing setup, `./script/build_and_run.sh --verify` builds the Debug target, opens it and checks that it stays running. Keep only one archive writer active.

### Set up the widgets

1. On each device, enter a [Fastmail API token](https://app.fastmail.com/settings/security) with JMAP, read-only access and Email selected. Prefer separate tokens. The app verifies the token before saving it in the local Keychain shared with its widget. A read-only Email credential can read mail, so keep it private. The widget connection only requests totals. Use a separate write token for the optional Mac archive.
2. On the Mac, open **Choose MailData** and select the MailData folder in the active version of the Apple Mail library, typically `~/Library/Mail/V…/MailData`. In the file picker use Shift-Command-G to go to `~/Library/Mail`. Allow access only to the needed data where macOS offers that choice. Compare the count with Mail’s own Remind Me view before relying on it.
3. To share that reading, turn on **Share count, time and completeness through iCloud** on one Mac. The Mac app reads every ten minutes while running. It remains in the menu bar when its window closes. If the Mac sleeps, the phone can still update Fastmail independently. iCloud delivery is asynchronous.
4. Search for **InboxRelay** in the widget gallery. Add the size you want and use **Edit Widget → Featured count** to choose the main number. The small widget shows one count. On medium, the selection goes in the center. Large shows the other counts below your selection. Use **Check for widgets** in the app to confirm installation.
5. For flags, turn on **Count flagged messages** in InboxRelay first. This adds a count-only query to the same Fastmail request. Each device has its own switch. It starts off, including after replacing a token. A missing flag result leaves the other counts available.
6. The widget’s refresh arrow checks Fastmail. The Mac supplies Remind Me on its own schedule. A small Remind Me widget has no refresh button.

**Connection trouble.** Use **Check connection**. If Keychain is locked, unlock the device and check again. To change credentials, go to **Manage connection → Replace token**. A failed test keeps the working credential. The separate Mac archive uses its own settings.

### Opening Apple Mail

Tap Drafts, Inbox or the unread badge in the widget or app. **Remind Me and Flagged are display-only.** Remind Me still refreshes and syncs. Open that view directly in Mail. The unread badge opens Mail’s Unread view when available. The displayed number counts only Drafts and Inbox. Apple Mail’s combined views can include other accounts and folders.

**Mac.** Use **Mailbox taps → Mail automation**. Allow InboxRelay to control Apple Mail when prompted. Drafts and Inbox use Mail’s built-in mailbox selection. If Mail doesn’t expose Unread to automation, use the sidebar or an individual shortcut.

**iPhone.** On the first tap, choose **Save InboxRelay Mail to Files**. Open the saved file in Files, tap **Add Shortcut** and keep the name **InboxRelay Mail**. You can also [download the same signed shortcut](https://github.com/dpinney/InboxRelay/raw/refs/heads/main/Apple/InboxRelay%20Mail.shortcut). If your existing shortcut works, keep it. Return to InboxRelay → Mailbox taps and choose **I added it** to test the selected folder. After setup, iOS can briefly show InboxRelay and Shortcuts before Mail opens. The shortcut receives only the selected folder name. It contains no email account info or token.

If a folder is unavailable or opens the wrong account, edit **InboxRelay Mail** in Shortcuts and select the appropriate mailbox in its Open Mailbox action. The actions are in the order Drafts, Unread, Inbox.

**Existing shortcuts.** Use Mailbox taps → Method to select the older Mail Counts iPhone or Mac shortcut, the separate MailInbox / MailDrafts / MailUnread iPhone shortcuts, or custom shortcuts named InboxRelay Inbox, InboxRelay Drafts and InboxRelay Unread. A reported shortcut error returns you to setup.

### Disconnecting

**Disconnect** in the Mail tab clears the widget credential and cached counts on that device. The Archive tab has separate Pause and Disconnect controls. Removing a widget alone does not revoke a token. Revoke unused tokens in Fastmail.

**Stop and clear** on the Mac removes the folder selection and local reading. If sharing was enabled, it also requests removal of the shared reading. You can still use it if InboxRelay loses access to MailData. If Keychain is unavailable, unlock the Mac and try **Stop and clear** again.

## Check the Mac archive from iPhone

On the Mac with the connected archive, enable **Archive → Share archive status with iPhone**. This optional setting is off by default and independent of Remind Me sharing. The iPhone shows the result and time of the last check. After ten minutes with no update, it flags the delay unless the last state was Paused. Sleep and iCloud delays can both cause this.

Only the state and timestamp go to iCloud. The phone cannot start, pause or retry an import. Turning sharing off or disconnecting the archive requests removal of the status.

## Archive on the Mac

[Follow the archive setup guide](Docs/Archive.md) to select synced databases, compare a local preview and enable imports. A separate Mac-only Keychain credential gives the writer JMAP Email read/write access. GitHub and the widgets never run the archive. For names on new texts, choose **Archive → Enable contact names** and allow Contacts access on that Mac.

| Source | Contents |
| --- | --- |
| Messages | Synced SMS and iMessage text, group details and supported conversation events |
| Calls | Missed, incoming and outgoing records with available caller details and duration |
| Voicemail | Metadata and supported transcripts when available |

InboxRelay imports both directions directly into Fastmail’s **Archive** and marks each copy **read** at creation. This also applies to any history you select. Existing copies retain their folders and read status. If Archive is unavailable, imports stop. It sends no texts or outgoing email. Reply in Messages. Media, call audio and voicemail audio stay on the device. Email copies can contain sensitive texts including login codes.

The Mac requests checks every two minutes while running and checks again after wake. **Verify recent copies** searches for up to five confirmed messages per selected source without writing anything to Fastmail. A private ledger and deterministic Message-IDs suppress repeat imports and flag uncertain writes for review. Apple's local databases are undocumented. Coverage depends on macOS, sync and source retention.

## Build checks

Run `swift test` to exercise source parsing, mail counts, scoped credentials, archive routing and recovery with synthetic records and intercepted JMAP responses. On Linux install the SQLite and OpenSSL development headers. The optional `swift run relay-check --help` diagnostics print aggregate counts for specified files.

The [Swift workflow](.github/workflows/swift.yml) runs the tests and builds both Release apps and embedded widgets on GitHub-hosted Mac runners. A clean iPhone simulator and a standalone Mac launch check exercise startup with no personal data. Once you add the single signing secret, successful owner pushes to `main` also produce an encrypted, signed download for your devices. Pull requests run unsigned checks. See [automatic signing](Docs/Signing.md) for browser setup, installation and renewal.
