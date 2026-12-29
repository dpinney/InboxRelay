# InboxRelay

[![Swift tests and Apple builds](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml/badge.svg)](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml)

InboxRelay is a native SwiftUI app and medium WidgetKit widget for iPhone and Mac. It shows Inbox, Drafts and Apple Mail’s Remind Me, with a separate unread badge. The Mac can supply the reminder count to the phone through iCloud. It can also archive synced texts, call history and available voicemail transcripts to Fastmail.

![InboxRelay in light and dark mode with example counts](Docs/MailCard.png)

*Sample counts rendered by SwiftUI on macOS.*

**Personal development build.** [Set up signing and install](Docs/Signing.md) · [Preview the archive and switch over](Docs/Archive.md)

The archive is off by default. Use the local preview while your old relay is still running. Only one writer should be active after switching. The signing checks and archive tests run with synthetic data. Real device permissions, sync, widget taps and a live Fastmail import need a check on your devices.

## Download a build

For installation and automatic updates on both devices, use [internal TestFlight delivery](Docs/TestFlight.md). The browser setup uses two App Store Connect records and one additional GitHub environment secret.

Sign in to GitHub in your browser and open the latest successful main run under [Actions → Swift](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml?query=branch%3Amain). Under **Artifacts**, choose a ZIP. GitHub keeps the following downloads for 30 days.

- **InboxRelay-Mac-Standalone.zip** runs on macOS 14+ for Apple silicon and Intel. Unzip and open **InboxRelay Standalone.app** to try mail counts and the Mac archive. It has an ad hoc signature and no Apple notarization, so macOS may block it. Tokens stay in memory and archiving stops on quit. This edition has no widget, iCloud sync or login item.
- **InboxRelayMac-Unsigned.zip** and **InboxRelayPhone-Unsigned.zip** contain the full compiled apps with WidgetKit extensions. They require Apple signing and provisioning for use on your devices. The iPhone ZIP cannot be installed directly.

For your own installable builds, [set up GitHub signing](Docs/Signing.md). The signing job publishes a separate encrypted artifact when configured.

## Where the numbers come from

| Indicator | Source | Behavior |
| --- | --- | --- |
| Inbox and Drafts | Fastmail JMAP on each device | Message counts for the primary account. No sender, subject or body is requested. |
| Unread | Inbox and Drafts | Counts each unread message once, excluding messages with the seen or draft flag. A reminder can refer to the same message, so the three large counts should never be summed. |
| Remind Me | Apple Mail’s local index on one Mac | Includes all locally indexed accounts. No access to the iPhone Mail store is needed. The phone sees a count, timestamp and completeness flag when sharing is enabled. |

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

### Set up the widgets

1. On each device, enter a [Fastmail API token](https://app.fastmail.com/settings/security) with JMAP, read-only access and Email selected. Prefer separate tokens. The app verifies the token before saving it in the local Keychain shared with its widget. A read-only Email credential can read mail, so keep it private. The widget connection only requests totals. Use a separate write token for the optional Mac archive.
2. On the Mac, open **Choose MailData** and select the MailData folder in the active version of the Apple Mail library, typically `~/Library/Mail/V…/MailData`. In the file picker use Shift-Command-G to go to `~/Library/Mail`. Allow access only to the needed data where macOS offers that choice. Compare the count with Mail’s own Remind Me view before relying on it.
3. To share that reading, turn on **Share count, time and completeness through iCloud** on one Mac. The Mac app reads every ten minutes while running. It remains in the menu bar when its window closes. If the Mac sleeps, the phone can still update Fastmail independently. iCloud delivery is asynchronous.
4. Open the widget gallery on each device, search for **InboxRelay** and add the medium widget. Use the refresh button in the app for a manual check.

### Opening Apple Mail

The widget works without Shortcuts for counts. Each tap opens the host app and requests a named Apple Shortcut. Test those routes under **Widget taps**.

- Create shortcuts named **InboxRelay Inbox**, **InboxRelay Drafts** and **InboxRelay Remind Me**. In each, use Mail’s **Open Mailbox** action and select the corresponding mailbox. If Remind Me is absent from the device’s picker, **Open App → Mail** is a fallback and requires selecting the mailbox manually.
- Existing Mail Counts users can enable the compatibility switch for Inbox and Drafts. The app then passes the mailbox name to **Mail Counts iPhone** or **Mail Counts Mac**. Remind Me still uses its own shortcut.

Mail’s combined views can include other accounts. Tapping a widget can briefly show the host and Shortcuts. The app accepts only the three fixed routes and never puts a token or counts in the URL.

### Disconnecting

**Disconnect** in the Mail tab clears the widget credential and cached counts on that device. The Archive tab has separate Pause and Disconnect controls. **Stop and clear** on the Mac removes its folder selection and local reading and requests removal of the shared reading if enabled. Removing a widget alone does not revoke a token. Revoke unused tokens in Fastmail.

## Archive on the Mac

[Follow the archive setup guide](Docs/Archive.md) to select synced databases, compare a local preview and enable imports. A separate Mac-only Keychain credential gives the writer JMAP Email read/write access. GitHub and the widgets never run the archive.

| Source | Contents |
| --- | --- |
| Messages | Synced SMS and iMessage text, group details and supported conversation events |
| Calls | Missed, incoming and outgoing records with available caller details and duration |
| Voicemail | Metadata and supported transcripts when available |

Incoming copies appear in Inbox unread. Outgoing copies appear in Sent read. The writer uses JMAP import. It sends no texts or outgoing email. Reply in Messages. Media, call audio and voicemail audio stay on the device. Email copies can contain sensitive texts including login codes.

The Mac reads selected stores every two minutes while running. A private ledger and deterministic Message-IDs suppress repeat imports and flag uncertain writes for review. Apple's local databases are undocumented. Coverage depends on macOS, sync and source retention.

## Build checks

Run `swift test` to exercise source parsing, mail counts, scoped credentials, archive routing and recovery with synthetic records and intercepted JMAP responses. On Linux install the SQLite and OpenSSL development headers. The optional `swift run relay-check --help` diagnostics print aggregate counts for specified files.

The [Swift workflow](.github/workflows/swift.yml) runs the tests and builds both Release apps and embedded widgets on standard GitHub-hosted Mac runners. Once you add the single signing secret, successful owner pushes to `main` also produce an encrypted, signed download for your devices. Pull requests run unsigned checks. See [automatic signing](Docs/Signing.md) for browser setup, installation and renewal.
