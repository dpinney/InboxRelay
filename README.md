# InboxRelay

InboxRelay is a Swift prototype for one mail widget on iPhone and Mac, backed by a local Mac archive worker. It is under development. It does not monitor Messages, send texts or write to Fastmail.

## What works in this revision

- **MailCore** fetches message counts for the primary Fastmail Inbox and Drafts using read-only JMAP access. An unread badge covers the union of those two folders. It avoids double-counting a message with two labels. No email bodies are requested.
- **MailIndex** reads Apple Mail’s local Remind Me metadata for a folder the user explicitly selects. The count covers all locally indexed accounts. This experimental adapter uses undocumented formats and can return a partial or unavailable result. It does not modify Mail.
- **MailCard** provides the medium SwiftUI layout. Each source has a timestamp. A missing source shows a dash, while an incomplete or old reading gets a warning.
- **ArchiveLedger** keeps an on-disk SQLite work queue for messages, calls and voicemails. A replay of the same source IDs does not enqueue duplicate work. Uncertain writes go to reconciliation before another attempt. The queue records opaque IDs and states only.

## Try it

With Xcode and Swift 5.9 or newer, run `swift test`. All fixtures are synthetic. For Linux, install SQLite development headers. No credentials are required.

Run `swift run relay-check --help` for the read-only Mac diagnostic. To check your own Mac, pass `--mail-data` and the path of the versioned MailData directory inside your Mail library. Only run this from a trusted location with access to that folder. The tool prints a count, a timestamp and a partial flag. Compare with the Remind Me mailbox in Mail. No file upload is involved.

## Planned integration

The iPhone and Mac can each obtain Fastmail totals independently. A Mac that already syncs Apple Mail would privately share only a Remind Me summary with the phone. No other device should interpret an offline Mac as zero reminders.

An optional Mac worker would rescan synced Messages and Phone records, enqueue stable source identifiers and import email copies via JMAP. It would use a separate write-capable credential and keep it out of the widgets. An interrupted import must be checked by Message-ID before retry. Event capture, message bodies, voicemail processing, delivery, and any reply-by-text bridge are separate work. End-to-end reliability depends on the completeness of local sync, source retention and permissions. Do not turn off a working relay on the strength of these tests.

Never include real mail indexes, message databases, tokens, credentials or personal communications in this repository, issues, logs or CI artifacts.
