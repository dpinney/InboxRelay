# Archive messages and calls on one Mac

InboxRelay copies the history this Mac can read into your own Fastmail account. The Mac app runs the archive. Both widgets and the iPhone app remain read-only. No GitHub runner receives your history or Fastmail token.

## Start with a local preview

1. Check that recent texts appear in Messages on the Mac. Use [Messages in iCloud or Text Message Forwarding](https://support.apple.com/en-us/102545). For recent calls and carrier voicemail, check [iCloud for Phone & FaceTime](https://support.apple.com/guide/icloud/mmc2662aa6e0/icloud). Verify that the events actually appear on the Mac. Phone and voicemail availability depend on the operating system, iCloud and your carrier.
2. In **InboxRelay → Archive**, choose one or more databases below. Press Shift-Command-G in a file picker and paste the path. In TestFlight, select the folder containing each database. In other builds, select the database itself. Leave the files alongside it in place. Allow the necessary access in macOS. If blocked, check Privacy & Security for access to the selected data. Some versions require Full Disk Access for the installed Mac app. Quit and reopen after a permission change. Remove a source if you don’t want to grant access.
3. Press **Preview locally**. No archive token is necessary. By default this counts the past 24 hours. Compare both directions of a conversation and one call with the originals. A partial record may have a missing sender, omitted media, missing transcript or unreadable body. Check that an unavailable source is resolved or removed. A successful read of an empty store cannot prove sync works.
4. Keep any previous relay running during preview. For a first live run, leave **Include history** off. If you want older mail, choose an explicit start time and preview again. The preview counts eligible source records before deduplication.

| Source | Typical file under the current user’s home directory |
| --- | --- |
| Messages | `~/Library/Messages/chat.db` |
| Calls | `~/Library/Application Support/CallHistoryDB/CallHistory.storedata` |
| Voicemail on supported Macs, typically macOS 26 or later | `~/Library/Group Containers/group.com.apple.FaceTime/com.apple.facetimemessagestored/Data Store/FaceTimeMessageStore-local.sqlitedb` |

## Switch over without two writers

1. Create a separate [Fastmail API token](https://app.fastmail.com/settings/security) for the Mac with JMAP **Email** read/write access. Leave sending and unrelated scopes off. The widget needs its own read-only token. Use **Connect** on the Archive tab and verify the account shown. Connecting checks your account and Archive permissions without writing mail. If Fastmail has no writable Archive mailbox, imports stop without falling back to Inbox or Sent. Only a live import demonstrates that the token can write.
2. Check your privacy preferences. Copies can include login codes, group conversations, phone numbers and transcripts. These become ordinary email and may appear in notifications, search results, backups or downstream mail integrations. The archive retains copies even if you delete or unsend the original. Turn off mail previews if needed.
3. Disable previous archive automations, including any fallback triggers that rescan Messages. Leave the old shortcut installed until you have checked the results. Its copies use different IDs. Importing an overlapping date range can duplicate them. Keep only one active Mac writer for this account.
4. Select **Start archiving**, confirm the destination, sources and time, then test texts and calls in both directions, including a missed call. Use **Check now** after sync. Verify each event has one **read** copy in **Archive** and none in Inbox or Sent. Press **Check now** again and verify no duplicate. Try another event with the Mac asleep and check it after wake. If something is missing, pause InboxRelay before restarting your prior relay.
5. Keep the app open on that Mac. Closing the window leaves the menu-bar app running. **Open InboxRelay at login** is optional. The timer requests checks every two minutes while running. Sleep, App Nap, network conditions and iCloud can delay them.

**Pause** cancels new work. A request already in flight may finish. Restarting with the original start time catches up the paused interval. Clearing the date starts from now. **Disconnect** removes the Mac writer’s local credential and saved plan. Revoke the token in Fastmail to invalidate it. Neither action deletes prior mail or local deduplication records.

## Contact names on new texts

With Messages selected and the archive account connected, choose **Archive → Enable contact names** on the Mac and allow Contacts access. You can do this while the archive is running. Use **Include contact names in texts** to turn matching on or off. A different archive account starts with the setting off.

The Mac looks up the number locally when preparing a new text copy. A unique match appears as **Alex Rivera (+16175550123)** in the direct conversation subject and in From for incoming texts or To for outgoing texts. In a group, only the incoming sender label changes. Unknown and ambiguous numbers keep their original labels. Without permission, archiving continues with the original labels. Only the matching name is added to the copy saved in Fastmail. Existing copies stay unchanged. A change of subject can start a new thread in a mail client.

## What reaches Fastmail

| Event | Archived copy |
| --- | --- |
| SMS, iMessage and other synced Messages texts | Plain text, service, time, direction and available conversation or group details. Attachments and rich media are marked as omitted. Some reactions, edits and retractions have their own entries. |
| Incoming, missed or outgoing call | Date, direction, available caller ID, service and duration. Missed can include declined calls. The log can also contain FaceTime and third-party calls. No recording. |
| Voicemail | Available caller, time, duration and a recognized automatic transcript if present and not marked sensitive. Audio stays in Phone. A late transcript may produce a second, more complete copy. |

Each new copy goes directly into Fastmail’s **Archive** with the **read** flag (`$seen`) set at creation. This covers both directions and any history you select. The widget’s Inbox and unread counts stay unchanged. InboxRelay preserves the original timestamp and leaves existing copies in their current folders with their current read status. Fastmail determines threading from the supplied subject and references.

InboxRelay uses [JMAP Email/import](https://www.rfc-editor.org/rfc/rfc8621.html#section-4.8). The message uses non-deliverable addresses under `inboxrelay.invalid`. **Reply in Messages.** Replying to the archived email cannot send an SMS. The app never submits outgoing email, sends texts, records calls or modifies the original databases.

## Pause, change the selection or replace a token

Pause requests cancellation. A copy already in flight can finish. The Mac records a local stop before saving the paused state to Keychain. If a warning appears, retry after unlocking Keychain. If both saves fail, the pause lasts only for the current session. Disconnect or revoke the writer token before quitting if the warning persists.

Removing a source keeps the prior start time for the remaining unchanged sources. Adding or redirecting a source resets the date choice. Check the date before restarting. After choosing **Replace token**, verify the new account or cancel the change, then preview again before restarting.

## Check the archive after a gap

1. Open **Archive** on the Mac. Check each source separately. Compare its newest observed event with Messages or Phone. A completed scan only covers history available to this Mac. A short follow-up scan can miss older changes, so the app retains warnings about skipped rows from the last full pass.
2. **Check now** scans back to the selected start time. This is a live check and can import new copies. When the Mac wakes, the app requests a check immediately. It requests a second scan of the selected range on the first check at least ten minutes later to catch delayed sync. If a pass is interrupted or reaches a batch limit, let the next check finish before drawing conclusions.
3. **Verify recent copies** is a read-only spot check. For each selected source, the app searches all Fastmail folders for up to five confirmed Message-IDs, newest in ledger order first. This sample can include earlier runs. It cannot find events that never reached the Mac. A mismatch can mean a deleted copy, delayed indexing or a gap. Check the listed IDs before deciding what to do. Verification never restores a message or changes its read state.

## Reliability and recovery

- Each record has a deterministic, account-scoped Message-ID. An exclusive SQLite ledger in `~/Library/Application Support/InboxRelay/Archive` stores opaque IDs and delivery state. It contains no message bodies or contact names. Keep that directory local. The selected paths and credential live in a Mac-only Keychain group.
- Each check scans overlapping history in pages. Restarting the app, pressing **Check now** or reaching the daily full check rereads from the selected start time. There is a limit of 40 new delivery checks per source per batch. Additional batches continue automatically. Missing or deleted events can only be recovered if the source still contains them. The queue is not a backup of those contents.
- Before writing, InboxRelay searches the account by Message-ID and verifies matches across folders. Connection failures before submission are retryable. A lost response or crash after submission triggers another lookup before further action. A missing search result alone never triggers an automatic repeat of an uncertain import.
- For a held item, expand **Check unconfirmed copies**. Copy its Message-ID and check all Fastmail folders, allowing time for indexing. Use **Check now** to recheck. Only use **I verified it’s missing** after independently confirming absence. The next run checks again before import. The original must still exist and fall within the active date range.
- Retry approval applies only to the specific attempt you reviewed. If that attempt changed, check again. If InboxRelay detects a damaged local ledger, pause archiving and preserve the ledger for recovery. Deleting it can allow copies you previously removed from Fastmail to reappear.
- Confirmed totals include previously matched copies. Queued totals count discovered work, excluding any unscanned rows. A confirmed item deleted from Fastmail stays confirmed locally. A fresh Mac can only detect copies already indexed by Fastmail. Remote exactly-once delivery is not guaranteed.

The readers depend on undocumented Apple storage formats. Changes to schemas, synchronization, retention and permissions can create gaps. Use synthetic examples for reports. Never attach your databases, logs containing private information, tokens or provisioning profiles to a public issue.

## Reproduce the recovery test

Run `swift test --filter ArchiveRecoveryStressTests` for three short, deterministic cases. For longer runs, set `RELAY_STRESS_SECONDS` to the run length, `RELAY_FIRST_SEED` to the first scenario and `RELAY_JITTER_MS` to the maximum simulated network delay per operation. For example, `RELAY_FIRST_SEED=1000 RELAY_STRESS_SECONDS=120 RELAY_JITTER_MS=12 swift test -c release --filter ArchiveRecoveryStressTests`.

Each case creates a temporary SQLite ledger and a synthetic mailbox. It varies page sizes, repeated events, missing sources, outages, lost acknowledgements and delayed indexing. It then deletes one confirmed record per source and checks that verification reports each gap and a replay leaves the deletions alone.

Set `RELAY_STRESS_LARGE=1` to use 129–257 records per source, batches of 40 and page sizes up to 128. These cases include duplicates both within a page and across page boundaries.
