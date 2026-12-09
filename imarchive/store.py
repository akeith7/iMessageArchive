"""The archive on the drive.

Layout under the archive root:
  snapshots/chat-<time>.db   every run's full copy of the Messages database
  blobs/ab/<sha256>.<ext>    attachments, stored once by content
  manifest.jsonl             checksum of every snapshot
  archive.db                 cumulative index of everything ever seen
  html/                      browsable pages (see browse.py)

archive.db only grows. A message deleted from Messages later stays here.
"""
import hashlib
import json
import shutil
import sqlite3
import time
from pathlib import Path

from . import source

SCHEMA = """
CREATE TABLE IF NOT EXISTS chats(guid TEXT PRIMARY KEY, identifier TEXT, display_name TEXT, participants TEXT);
CREATE TABLE IF NOT EXISTS messages(guid TEXT PRIMARY KEY, chat_guid TEXT, sender TEXT, is_from_me INT,
    date REAL, text TEXT, service TEXT);
CREATE INDEX IF NOT EXISTS messages_chat ON messages(chat_guid, date);
CREATE TABLE IF NOT EXISTS attachments(guid TEXT PRIMARY KEY, message_guid TEXT, name TEXT, mime TEXT,
    src_path TEXT, size INT, sha256 TEXT, blob TEXT);
CREATE TABLE IF NOT EXISTS src_files(path TEXT PRIMARY KEY, size INT, mtime REAL, sha256 TEXT, blob TEXT);
CREATE TABLE IF NOT EXISTS selections(chat_guid TEXT PRIMARY KEY, action TEXT);
CREATE TABLE IF NOT EXISTS runs(started REAL, snapshot TEXT, messages_added INT, attachments_added INT, missing INT);
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(guid UNINDEXED, text);
"""


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def open_index(root):
    con = sqlite3.connect(Path(root) / "archive.db")
    con.row_factory = sqlite3.Row
    con.executescript(SCHEMA)
    return con


def _store_blob(root, src, sha):
    rel = Path("blobs") / sha[:2] / (sha + src.suffix.lower())
    dest = Path(root) / rel
    if not dest.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".part")
        shutil.copyfile(src, tmp)
        if sha256_file(tmp) != sha:
            tmp.unlink()
            raise IOError(f"Copy of {src} did not match its checksum")
        tmp.rename(dest)
    return str(rel)


def _archive_file(root, idx, src):
    """Copy one attachment into the blob store, skipping files already seen unchanged."""
    st = src.stat()
    row = idx.execute("SELECT * FROM src_files WHERE path=?", (str(src),)).fetchone()
    if row and row["size"] == st.st_size and row["mtime"] == st.st_mtime and (Path(root) / row["blob"]).exists():
        return row["sha256"], row["blob"], False
    sha = sha256_file(src)
    existed = bool(list((Path(root) / "blobs" / sha[:2]).glob(sha + "*")))
    blob = _store_blob(root, src, sha)
    idx.execute("INSERT OR REPLACE INTO src_files VALUES(?,?,?,?,?)", (str(src), st.st_size, st.st_mtime, sha, blob))
    return sha, blob, not existed


def run(root, db_path=source.DEFAULT_DB, home=None, log=print):
    """Take a snapshot and merge anything new into the archive."""
    root = Path(root)
    (root / "snapshots").mkdir(parents=True, exist_ok=True)
    started = time.time()
    snap = root / "snapshots" / time.strftime("chat-%Y%m%dT%H%M%SZ.db", time.gmtime(started))
    n = 1
    while snap.exists():
        n += 1
        snap = snap.with_name(snap.stem.split("_")[0] + f"_{n}.db")
    source.snapshot(db_path, snap)
    with open(root / "manifest.jsonl", "a") as f:
        f.write(json.dumps({"path": str(snap.relative_to(root)), "sha256": sha256_file(snap),
                            "size": snap.stat().st_size}) + "\n")

    idx = open_index(root)
    src = source.open_readonly(snap)
    for c in source.chats(src):
        idx.execute("INSERT OR REPLACE INTO chats VALUES(?,?,?,?)",
                    (c["guid"], c["chat_identifier"], c["display_name"], c["participants"]))
    added = 0
    for m in source.messages(src):
        if idx.execute("SELECT 1 FROM messages WHERE guid=?", (m["guid"],)).fetchone():
            continue
        text = source.message_text(m)
        idx.execute("INSERT INTO messages VALUES(?,?,?,?,?,?,?)",
                    (m["guid"], m["chat_guid"], m["sender"], m["is_from_me"],
                     source.apple_date(m["date"]), text, m["service"]))
        if text:
            idx.execute("INSERT INTO messages_fts VALUES(?,?)", (m["guid"], text))
        added += 1
    att_added = missing = 0
    for a in source.attachments(src):
        have = idx.execute("SELECT sha256 FROM attachments WHERE guid=?", (a["guid"],)).fetchone()
        path = source.resolve_attachment(a["filename"], home)
        if path and path.is_file():
            sha, blob, new = _archive_file(root, idx, path)
            att_added += new
            idx.execute("INSERT OR REPLACE INTO attachments VALUES(?,?,?,?,?,?,?,?)",
                        (a["guid"], a["message_guid"], a["transfer_name"], a["mime_type"],
                         str(path), path.stat().st_size, sha, blob))
        elif not (have and have["sha256"]):
            missing += 1
            idx.execute("INSERT OR REPLACE INTO attachments VALUES(?,?,?,?,?,?,NULL,NULL)",
                        (a["guid"], a["message_guid"], a["transfer_name"], a["mime_type"],
                         a["filename"], a["total_bytes"]))
    idx.execute("INSERT INTO runs VALUES(?,?,?,?,?)", (started, snap.name, added, att_added, missing))
    idx.commit()
    src.close()
    idx.close()
    log(f"Snapshot {snap.name}: {added} new messages, {att_added} new attachments.")
    if missing:
        log(f"WARNING: {missing} attachments are not downloaded on this Mac and were not archived. "
            "Set Messages attachments to Download All, wait for sync, and run again.")
    return {"messages_added": added, "attachments_added": att_added, "missing": missing}


def verify(root, db_path=None, home=None, deep=False, log=print):
    """Check the archive is intact and, given the live database, complete.

    Returns (problems, unsafe_chats). unsafe_chats holds the chat guids that have
    a message or attachment on this Mac that is not safely in the archive.
    """
    root = Path(root)
    problems, unsafe = [], set()
    idx = open_index(root)
    if idx.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
        problems.append("archive.db failed its integrity check")
    manifest = root / "manifest.jsonl"
    for line in manifest.read_text().splitlines() if manifest.exists() else []:
        e = json.loads(line)
        p = root / e["path"]
        if not p.exists():
            problems.append(f"missing snapshot {e['path']}")
        elif sha256_file(p) != e["sha256"]:
            problems.append(f"corrupt snapshot {e['path']}")
    checked = set()
    for a in idx.execute("SELECT a.guid, a.blob, a.sha256, a.name, m.chat_guid FROM attachments a "
                         "LEFT JOIN messages m ON m.guid = a.message_guid"):
        bad = None
        if not a["blob"]:
            bad = f"attachment never archived: {a['name']}"
        elif a["blob"] not in checked:
            p = root / a["blob"]
            if not p.exists():
                bad = f"missing attachment file {a['blob']}"
            elif sha256_file(p) != a["sha256"]:
                bad = f"corrupt attachment file {a['blob']}"
            checked.add(a["blob"])
        if bad:
            problems.append(bad)
            unsafe.add(a["chat_guid"])
    if db_path:
        live = source.open_readonly(db_path)
        for m in source.messages(live):
            if not idx.execute("SELECT 1 FROM messages WHERE guid=?", (m["guid"],)).fetchone():
                problems.append(f"message on this Mac is not archived yet: {m['guid']}")
                unsafe.add(m["chat_guid"])
        for a in source.attachments(live):
            row = idx.execute("SELECT a.sha256, m.chat_guid FROM attachments a LEFT JOIN messages m "
                              "ON m.guid = a.message_guid WHERE a.guid=?", (a["guid"],)).fetchone()
            if not row:
                problems.append(f"attachment on this Mac is not archived yet: {a['transfer_name']}")
                continue  # its message is reported above
            path = source.resolve_attachment(a["filename"], home)
            if deep and row["sha256"] and path and path.is_file() and sha256_file(path) != row["sha256"]:
                problems.append(f"attachment changed since it was archived: {a['transfer_name']}")
                unsafe.add(row["chat_guid"])
        live.close()
    idx.close()
    log("Archive verified: no problems found." if not problems else f"Verify found {len(problems)} problems.")
    return problems, unsafe
