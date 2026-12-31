# Install InboxRelay with TestFlight

GitHub builds the Mac and iPhone apps with their widgets. For private testing, the workflow uploads each app to its own record with **TestFlight Internal Only** enabled. It never submits for App Store review. There is no cable or local build step to install a beta.

## Updating an existing install

In TestFlight, update **InboxRelay** on iPhone or **InboxRelay for Mac** on the Mac. Use the native Mac build on Apple silicon. It includes the archive and Mail automation. The apps share source code and a release number, with a separate signed binary for each platform. Keep your existing tokens and shortcuts.

For a quick check, open Mail on each device, refresh and compare the two timestamps. A Fastmail refresh works even with the other device asleep. With archive status sharing enabled on the Mac, check the iPhone after the next archive pass and iCloud sync. The two sharing switches are independent.

## One-time setup in your browser

1. In [App Store Connect → Apps](https://appstoreconnect.apple.com/apps), create or reuse two app records. Choose the existing iOS host ID for **InboxRelay** and the existing macOS host ID ending in `.mac` for **InboxRelay for Mac**. Example SKUs are `inboxrelay-ios` and `inboxrelay-mac`. Use unique names if needed. The two `.widget` IDs are embedded extensions, so they need no app records.
2. On each record, open **TestFlight → Internal Testing → +**. Create a private group with **Enable automatic distribution**, then add your own App Store Connect user. If Apple asks for test information, complete it there. Keep external testing off.
3. Under [Users and Access → Integrations → App Store Connect API](https://appstoreconnect.apple.com/access/integrations/api), request API access if needed. Create a dedicated **Team Key** authorized for provisioning, cloud distribution signing and build uploads. Admin has cloud signing by default and broad account access. Team keys apply across all apps. Use the least privilege your account supports. An individual key cannot manage provisioning. Download the private `.p8` once and keep it private.
4. In [GitHub → apple-signing](https://github.com/dpinney/InboxRelay/settings/environments/32557946717/edit), keep deployment restricted to `main`. Keep the existing `INBOXRELAY_SIGNING` secret. Add **one environment secret** named `INBOXRELAY_TESTFLIGHT`. Paste the Key ID on line 1, the Issuer ID on line 2, then the entire contents of the downloaded file, including both boundary lines. Use a plain text editor. The format is shown below.

   ```text
   KEY_ID
   ISSUER_ID
   -----BEGIN PRIVATE KEY-----
   (the lines from your downloaded file)
   -----END PRIVATE KEY-----
   ```

5. Open [Actions → Swift](https://github.com/dpinney/InboxRelay/actions/workflows/swift.yml) and choose **Run workflow → main** once. Saving the secret alone does not start a run. Later owner pushes to main upload both builds automatically. Wait for the **Internal TestFlight** summaries and then for Apple to finish processing. After upload the job checks the exact platform, release version and build number for up to eight minutes using a read-only App Store Connect query. Only a valid, unexpired build in internal testing counts as confirmed. If processing is still pending or the lookup fails, check TestFlight before starting another upload. A new deployment must set the two numeric app IDs in `Tools/Signing/build_status.py` for these checks.

Install [TestFlight](https://testflight.apple.com/) on both devices. Accept the invitations, install the matching app on each device, and turn on **Automatic Updates**. Add InboxRelay from the widget gallery after first launch. Each build is valid for 90 days. To refresh an unchanged beta, run the workflow again before it expires.

## Mac permissions and archive

TestFlight uses a sandboxed Mac host. In **Mail**, choose the current **MailData** folder. In **Archive**, choose the folder containing each [history database](Archive.md), so the read-only permission covers neighboring SQLite files. macOS can still deny access to protected data. Confirm the counts and **Preview locally** before relying on this build. The development app and TestFlight app have separate archive settings and local ledgers. Pause the previous writer before switching on the new one. Avoid overlapping backfills. Keep your old setup if preview cannot read the required sources.

## How the workflow handles keys

- Only owner pushes and owner-initiated manual runs on main may sign. The environment protects the two secrets. Anyone who can change trusted main code could misuse these keys. Restrict write access, review changes and revoke compromised credentials in Apple’s portal.
- The existing [development signing bundle](Signing.md) supplies the team, bundle IDs and development identity. Renew it before its certificate or profiles expire. Without the TestFlight secret, the workflow verifies development-signed archives and skips delivery. An invalid secret stops the job.
- With the TestFlight secret, Xcode uses automatic provisioning when archiving and Apple cloud signing when exporting. Each run and retry gets a new build number. The two platforms upload independently. Private archives and API keys stay on the ephemeral runner. The separate personal-download job continues to publish its encrypted fallback.
- The apps use system networking, Keychain and Apple cryptography on Apple platforms. The project declares no non-exempt encryption. Recheck that declaration when dependencies or cryptography change.

[Apple cloud signing](https://developer.apple.com/videos/play/wwdc2021/10204/) · [Team key access](https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api) · [Internal groups](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/) · [App records](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/)
