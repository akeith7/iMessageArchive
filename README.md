# iMessageArchive

A Mac app that archives your iMessages to an encrypted disk image on an
external drive, lets you browse and search the archive, and can then delete
chosen threads from Messages to free iCloud space.

Apple has no API for Messages in iCloud, so the app reads what Messages syncs
down to this Mac: `~/Library/Messages/chat.db` and the `Attachments` folder.

## Build and run

You need Xcode or the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/akeith7/iMessageArchive.git
cd iMessageArchive
./Scripts/build-app.sh
open "build/iMessage Archive.app"
```

You can also open `Package.swift` in Xcode and press Run, or use `swift run`.
`swift test` runs the tests against a synthetic Messages database.

## Before the first run

1. In Messages settings, turn on Messages in iCloud and set attachments to
   **Download All**. Wait for the sync to finish.
2. In System Settings, Privacy & Security, give **Full Disk Access** to
   iMessage Archive (or to Terminal or Xcode if you start it from there).

## Using it

1. Type a passphrase and click **Create new…** to make the encrypted archive on
   your external drive. Later, choose it and click **Unlock**. There is no way
   to recover a forgotten passphrase.
2. **Archive** tab: **Archive now** copies everything new. **Verify** checks
   every checksum and that nothing on the Mac is missing from the archive.
   **Browse conversations** opens the archive in your browser.
3. **Search** tab: find messages by words and, optionally, by person.
4. **Free iCloud space** tab: select threads, one or many, and mark them
   `delete` or `keep`. Sort by size or by last activity to pick in bulk.
   **Delete marked from Messages…** verifies first, shows exactly what will be
   deleted and what is skipped, and asks you to type a confirmation.

Runs are incremental and the archive only grows. A message deleted from
Messages later stays in the archive. Each run also keeps a full copy of the
database under `snapshots/` as the lossless master.

## About deleting

- Deleting removes the thread from iCloud on every device. Keep a second copy
  of the archive on another drive before you delete anything.
- The app drives the Messages app to delete one conversation at a time, and
  re-reads the database after each one. It stops at once if the thread did not
  disappear or if any other thread lost messages.
- macOS will ask for **Accessibility** and **Automation** permission. Do not
  use the Mac while a deletion runs. Apple offers no supported way to do this,
  so the menu scripting in `Sources/ArchiveCore/Deleter.swift` may need
  adjusting after a macOS update. The sheet starts with "delete only the first
  thread" ticked so you can check the result before going further.
- Messages shows iMessage and SMS with the same person as one conversation, so
  both are deleted together, and both must be verified.
- Group chats whose participant list matches another group are skipped. Delete
  those by hand in Messages.
- Deleted threads sit in Recently Deleted in Messages for a while. iCloud space
  is freed once they are purged from there.

## Layout

- `Sources/ArchiveCore`: the engine (snapshot, attachments, verify, search,
  HTML pages, delete planning, disk image).
- `Sources/iMessageArchive`: the SwiftUI app.
- `Tests/ArchiveCoreTests`: tests.
