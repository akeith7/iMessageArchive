# iMessageArchive

Archives your iMessages from a Mac to an encrypted disk image on an external
drive, lets you browse and search the archive, and can then delete chosen
threads from Messages to free iCloud space.

Apple has no API for Messages in iCloud, so the tool reads what Messages syncs
down to this Mac: `~/Library/Messages/chat.db` and the `Attachments` folder.

## Before the first run

1. In Messages settings, turn on Messages in iCloud and set attachments to
   **Download All**. Wait for the sync to finish.
2. Give your terminal **Full Disk Access** (System Settings, Privacy & Security).
3. Install: `pip install .` (Python 3.9 or newer, no other dependencies).

## Use

```sh
export IMARCHIVE="/Volumes/MyDrive/iMessageArchive.sparsebundle"
imarchive init            # create the AES-256 encrypted image, asks for a passphrase
imarchive run             # snapshot the database, copy new attachments, rebuild HTML
imarchive verify --deep   # check every checksum and that nothing on the Mac is missing
imarchive search "pineapple" --who alice
imarchive threads         # list conversations, largest first, with ids
```

To browse, double-click the image in Finder, enter the passphrase, and open
`html/index.html`.

Runs are incremental and the archive only grows. A message deleted from
Messages later stays in the archive. Each run also keeps a full copy of the
database under `snapshots/` as the lossless master.

## Freeing iCloud space

```sh
imarchive mark delete 3 7 12            # by id from `imarchive threads`
imarchive mark delete --older-than 730  # bulk: no activity in two years
imarchive mark delete --min-mb 500      # bulk: heavy threads
imarchive mark keep 4                   # never touch this one
imarchive checklist                     # verify, then write safe-to-delete.md
imarchive delete --dry-run              # show what would be deleted
imarchive delete --limit 1              # delete one thread, then check Messages
imarchive delete
```

`delete` only touches threads that are marked `delete` and pass a fresh verify.
It asks you to type a confirmation, drives the Messages app to delete one
conversation at a time, and re-reads the database after each one. It stops at
once if the thread did not disappear or if any other thread lost messages.

Things to know:

- Deleting removes the thread from iCloud on every device. Keep a second copy
  of the archive on another drive before you delete anything.
- The terminal needs **Accessibility** permission, and you should not use the
  Mac while it runs. Apple offers no supported way to do this, so the menu
  scripting in `imarchive/deleter.py` may need adjusting after a macOS update.
- Messages shows iMessage and SMS with the same person as one conversation, so
  both are deleted together, and both must be verified.
- Group chats whose participant list matches another group are skipped. Delete
  those by hand using `safe-to-delete.md`.
- Deleted threads sit in Recently Deleted in Messages for a while. iCloud space
  is freed once they are purged from there.

## Tests

`python -m pytest` runs against a synthetic Messages database.
