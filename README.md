# InboxRelay

[![Swift tests and Apple builds](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml/badge.svg)](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml)

InboxRelay is a native SwiftUI app and medium WidgetKit widget for iPhone and Mac. It shows Inbox, Drafts and Apple Mail’s Remind Me, with a separate unread badge. The Mac can supply the reminder count to the phone through iCloud.

![InboxRelay in light and dark mode with example counts](Docs/MailCard.png)

*Sample counts rendered by SwiftUI on macOS.*

**Developer preview.** The workflow builds the apps and extensions without signing, runs synthetic tests and renders the card with sample numbers. Real account setup, signed installs, Mail access, widget taps and iCloud propagation need device testing. The archive components are experimental. No version here sends texts, records calls or writes mail. Keep any existing relay enabled.

## Where the numbers come from

| Indicator | Source | Behavior |
| --- | --- | --- |
| Inbox and Drafts | Fastmail JMAP on each device | Message counts for the primary account. No sender, subject or body is requested. |
| Unread | Inbox and Drafts | Counts each unread message once, excluding messages with the seen or draft flag. A reminder can refer to the same message, so the three large counts should never be summed. |
| Remind Me | Apple Mail’s local index on one Mac | Includes all locally indexed accounts. No access to the iPhone Mail store is needed. The phone sees a count, timestamp and completeness flag when sharing is enabled. |

The two time stamps are independent. A dash means unavailable. A partial result has incomplete metadata. Stale means that the sample is at least an hour old. A partial zero never replaces a previously verified reading. WidgetKit chooses the actual refresh cadence. The widget requests updates after 15 minutes.

## Install a personal build

Use Xcode with support for your phone, a paid Apple Developer team, iOS 17 or newer and macOS 14 or newer. Use the same iCloud account on both devices for reminder sync. No personal account credentials belong in the checkout.

1. Download or clone this repository. Create a file named `Config/Local.xcconfig` next to `Signing.xcconfig`. The repository ignores this local override. Replace both example values.

   ```xcconfig
   DEVELOPMENT_TEAM = YOURTEAMID
   RELAY_BASE_ID = com.example.youruniqueinboxrelay
   ```

2. Open `InboxRelay.xcodeproj`. Sign in under Xcode settings. Use automatic signing and the same development team for all four targets. The project defines the shared Keychain group and iCloud key-value store. If automatic signing reports a capability error, check provisioning for all four identifiers. The iPhone app uses the base identifier, the other targets add `.widget`, `.mac` and `.mac.widget`.
3. Run **InboxRelayMac** on My Mac and **InboxRelayPhone** on the paired iPhone. Enable Developer Mode on the phone if prompted. Personal development builds must be renewed before their provisioning profiles expire.
4. On each device, enter a [Fastmail API token](https://app.fastmail.com/settings/security) with JMAP, read-only access and Email selected. Prefer separate tokens. The app verifies the token before saving it in the local Keychain shared with its widget. A read-only Email credential can read mail, so keep it private. The current code only requests totals.
5. On the Mac, open **Choose MailData** and select the MailData folder in the active version of the Apple Mail library, typically `~/Library/Mail/V…/MailData`. In the file picker use Shift-Command-G to go to `~/Library/Mail`. Allow access only to the needed data where macOS offers that choice. Compare the count with Mail’s own Remind Me view before relying on it.
6. To share that reading, turn on **Share count, time and completeness through iCloud** on one Mac. The Mac app reads every ten minutes while running. It remains in the menu bar when its window closes. If the Mac sleeps, the phone can still update Fastmail independently. iCloud delivery is asynchronous.
7. Open the widget gallery on each device, search for **InboxRelay** and add the medium widget. Use the refresh button in the app for a manual check.

### Opening Apple Mail

The widget works without Shortcuts for counts. Each tap opens the host app and requests a named Apple Shortcut. Test those routes under **Widget taps**.

- Create shortcuts named **InboxRelay Inbox**, **InboxRelay Drafts** and **InboxRelay Remind Me**. In each, use Mail’s **Open Mailbox** action and select the corresponding mailbox. If Remind Me is absent from the device’s picker, **Open App → Mail** is a fallback and requires selecting the mailbox manually.
- Existing Mail Counts users can enable the compatibility switch for Inbox and Drafts. The app then passes the mailbox name to **Mail Counts iPhone** or **Mail Counts Mac**. Remind Me still uses its own shortcut.

Mail’s combined views can include other accounts. Tapping a widget can briefly show the host and Shortcuts. The app accepts only the three fixed routes and never puts a token or counts in the URL.

### Disconnecting

**Disconnect** clears the local Fastmail credential and cached counts on that device. **Stop and clear** on the Mac removes its folder selection and local reading and requests removal of the shared reading if enabled. Removing a widget alone does not revoke a token. Revoke unused tokens in Fastmail.

## Archive feasibility

The source checks and queue are developer tools. They run separately from both widgets. Each check takes a local file or folder you supply. The diagnostic only prints totals. The app never scans your Messages or Phone database automatically.

```sh
swift test
swift run relay-check --help
```

| Check | What it establishes |
| --- | --- |
| `--mail-data` | A read-only union of locally indexed reminders and Apple Mail reminder dictionary records, with a partial flag. |
| `--messages` | Incoming and outgoing row counts in a selected Messages database. Reactions and other events may also be present. |
| `--calls` | The selected call history store has a recognized schema and a count of call rows. |
| `--voicemail` | The selected store contains message records and reports how many have type zero. This does not establish whether audio or transcripts are available. |

These adapters use undocumented Apple storage formats. macOS permissions, sync settings, OS updates, retention and the carrier can affect coverage. No private database is appropriate for an issue, test fixture, crash log or build artifact.

### How the archive should work

1. A single Mac worker would rescan synced history and checkpoint progress after durable enqueue. Supply stable account-scoped opaque event IDs. Preserve per-conversation threading. Do not use a phone number or message text as a queue identifier.
2. Keep only identifiers and state in the SQLite ledger. Reread each source event locally while available. Distinguish texts, group messages, reactions, edits, attachments, call records and voicemail. Explicitly surface gaps if content has disappeared.
3. Use a separate write-capable Fastmail credential in the worker. Import a copy into Inbox as unread for incoming messages and Sent as read for outgoing messages. No outbound mail submission is needed. Do not archive sensitive previews by default.
4. Reuse a deterministic Message-ID for each source event. When a write is interrupted or produces an uncertain response, reconcile with the destination before retrying. A transient search miss is inconclusive. The ledger prevents repeated local enqueue and cannot guarantee remote exactly-once delivery by itself.
5. Before enabling live writes, compare a read-only run against the existing relay, including an overnight outage and a busy group chat. Keep a single live writer. Treat email-to-text replies as a separate, explicitly authorized feature.

The worker, source-to-message conversion, destination reconciliation, attachment policy and remote writer are future work. No private messages or signing credentials are required by CI.

## Build checks

`swift test` exercises the JMAP client, reminder reader, schema checks and persistent queue. Linux tests require SQLite development headers. The two native schemes require Xcode. Standard GitHub-hosted macOS runners build the unsigned apps, check for the embedded extensions and publish a temporary sample image from the SwiftUI view. GitHub never runs a personal relay.
