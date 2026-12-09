"""Read-only access to the Messages database that macOS keeps on this Mac."""
import os
import sqlite3
from pathlib import Path

APPLE_EPOCH = 978307200  # 2001-01-01 UTC as Unix time
DEFAULT_DB = Path("~/Library/Messages/chat.db").expanduser()


def open_readonly(path):
    con = sqlite3.connect(f"file:{Path(path)}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    return con


def snapshot(src, dest):
    """Copy the database consistently (including the write-ahead log)."""
    with open_readonly(src) as s:
        d = sqlite3.connect(dest)
        try:
            s.backup(d)
        finally:
            d.close()


def apple_date(value):
    """Convert a Messages timestamp to Unix seconds. Newer systems use nanoseconds."""
    if not value:
        return None
    if value > 1e11:
        value = value / 1e9
    return value + APPLE_EPOCH


def decode_attributed_body(blob):
    """Pull the plain text out of a serialized NSAttributedString.

    Since macOS Ventura the `text` column is often empty and the body only
    exists in this blob. This reads the first NSString in the typedstream.
    """
    if not blob:
        return None
    i = blob.find(b"NSString")
    if i < 0:
        return None
    rest = blob[i + 8:]
    j = rest.find(b"+")
    if j < 0 or j > 8:
        return None
    rest = rest[j + 1:]
    if not rest:
        return None
    n = rest[0]
    if n == 0x81:
        n, rest = int.from_bytes(rest[1:3], "little"), rest[3:]
    elif n == 0x82:
        n, rest = int.from_bytes(rest[1:5], "little"), rest[5:]
    else:
        rest = rest[1:]
    return rest[:n].decode("utf-8", "replace")


def message_text(row):
    return row["text"] or decode_attributed_body(row["attributedBody"]) or ""


def resolve_attachment(filename, home=None):
    """Attachment paths are stored as ~/Library/Messages/Attachments/..."""
    if not filename:
        return None
    if filename.startswith("~"):
        return Path(home or os.path.expanduser("~")) / filename[2:]
    return Path(filename)


def chats(con):
    q = """SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name,
                  (SELECT group_concat(h.id, ', ') FROM chat_handle_join j
                   JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = c.ROWID) AS participants
           FROM chat c"""
    return con.execute(q).fetchall()


def messages(con):
    q = """SELECT m.guid, m.text, m.attributedBody, m.date, m.is_from_me, m.service,
                  h.id AS sender,
                  (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id
                   WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
           FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id"""
    return con.execute(q)


def attachments(con):
    q = """SELECT a.guid, a.filename, a.mime_type, a.transfer_name, a.total_bytes,
                  m.guid AS message_guid
           FROM attachment a
           JOIN message_attachment_join j ON j.attachment_id = a.ROWID
           JOIN message m ON m.ROWID = j.message_id"""
    return con.execute(q)
