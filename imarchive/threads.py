"""Listing conversations, searching, and choosing what to delete from iCloud."""
import time
from pathlib import Path

from . import store


def title(c):
    return c["display_name"] or c["participants"] or c["identifier"] or c["guid"]


def listing(root):
    idx = store.open_index(root)
    rows = idx.execute("""
        SELECT c.*, s.action,
               (SELECT count(*) FROM messages m WHERE m.chat_guid = c.guid) AS n,
               (SELECT max(date) FROM messages m WHERE m.chat_guid = c.guid) AS last,
               (SELECT coalesce(sum(a.size), 0) FROM attachments a JOIN messages m ON m.guid = a.message_guid
                WHERE m.chat_guid = c.guid) AS bytes
        FROM chats c LEFT JOIN selections s ON s.chat_guid = c.guid
        ORDER BY bytes DESC, n DESC""").fetchall()
    idx.close()
    return [dict(r, id=i + 1, title=title(r)) for i, r in enumerate(rows)]


def fmt_date(ts):
    return time.strftime("%Y-%m-%d", time.localtime(ts)) if ts else "-"


def fmt_row(r):
    return (f"{r['id']:>4}  {(r['action'] or '-'):<6} {r['n']:>7} msgs {r['bytes'] / 1e6:>9.1f} MB  "
            f"last {fmt_date(r['last'])}  {r['title']}")


def mark(root, action, ids=(), older_than_days=None, min_mb=None, everything=False):
    """Mark threads 'delete' or 'keep' (or 'clear'), by id or in bulk by filter."""
    rows = listing(root)
    chosen = [r for r in rows if r["id"] in set(ids)]
    if everything or older_than_days is not None or min_mb is not None:
        cutoff = time.time() - older_than_days * 86400 if older_than_days is not None else None
        for r in rows:
            if cutoff is not None and not (r["last"] and r["last"] < cutoff):
                continue
            if min_mb is not None and r["bytes"] < min_mb * 1e6:
                continue
            if r not in chosen:
                chosen.append(r)
    idx = store.open_index(root)
    for r in chosen:
        if action == "clear":
            idx.execute("DELETE FROM selections WHERE chat_guid=?", (r["guid"],))
        else:
            idx.execute("INSERT OR REPLACE INTO selections VALUES(?,?)", (r["guid"], action))
    idx.commit()
    idx.close()
    return chosen


def checklist(root, db_path, home=None, deep=False, log=print):
    """Threads marked for deletion that are proven safe to delete, after a fresh verify."""
    problems, unsafe = store.verify(root, db_path, home, deep, log=lambda *_: None)
    marked = [r for r in listing(root) if r["action"] == "delete"]
    safe = [r for r in marked if r["guid"] not in unsafe]
    blocked = [r for r in marked if r["guid"] in unsafe]
    lines = ["# Safe to delete from Messages", "",
             f"Generated {time.strftime('%Y-%m-%d %H:%M')}. Every thread below was re-checked against the archive.",
             "Deleting a thread in Messages removes it from iCloud on all your devices and cannot be undone.", ""]
    lines += [f"- [ ] {r['title']} ({r['n']} messages, {r['bytes'] / 1e6:.1f} MB, last {fmt_date(r['last'])})"
              for r in safe] or ["(nothing marked for deletion is safe yet)"]
    if blocked:
        lines += ["", "## Not safe yet, do not delete", ""]
        lines += [f"- {r['title']}: something on this Mac is not in the archive. Run the archive again."
                  for r in blocked]
    out = Path(root) / "safe-to-delete.md"
    out.write_text("\n".join(lines) + "\n")
    log(f"{len(safe)} threads safe to delete, {len(blocked)} blocked. Checklist: {out}")
    return safe, blocked


def search(root, query, who=None, limit=50):
    idx = store.open_index(root)
    q = """SELECT m.date, m.is_from_me, m.sender, m.text, c.display_name, c.participants, c.identifier, c.guid
           FROM messages_fts f JOIN messages m ON m.guid = f.guid LEFT JOIN chats c ON c.guid = m.chat_guid
           WHERE messages_fts MATCH ?"""
    args = [query]
    if who:
        q += " AND (c.participants LIKE ? OR c.display_name LIKE ? OR m.sender LIKE ?)"
        args += [f"%{who}%"] * 3
    rows = idx.execute(q + " ORDER BY m.date DESC LIMIT ?", args + [limit]).fetchall()
    idx.close()
    return rows
