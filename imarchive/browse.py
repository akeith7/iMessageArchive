"""Plain HTML pages generated from the cumulative archive, one per conversation."""
import hashlib
import html
import time
from pathlib import Path

from . import store, threads

CSS = """body{font:15px -apple-system,sans-serif;max-width:760px;margin:2em auto;padding:0 1em}
.m{margin:.4em 0;padding:.5em .8em;border-radius:12px;background:#e9e9eb;width:fit-content;max-width:75%}
.me{background:#0b84fe;color:#fff;margin-left:auto}.t{font-size:11px;opacity:.7}
img,video{max-width:320px;display:block;border-radius:8px}a{color:inherit}"""


def _page(title, body):
    return (f"<!doctype html><meta charset=utf-8><title>{html.escape(title)}</title>"
            f"<style>{CSS}</style><h1>{html.escape(title)}</h1>{body}")


def _attachment(a):
    if not a["blob"]:
        return f"<i>[attachment not archived: {html.escape(a['name'] or '')}]</i>"
    href = "../" + a["blob"]
    mime = a["mime"] or ""
    if mime.startswith("image/"):
        return f'<a href="{href}"><img loading=lazy src="{href}"></a>'
    if mime.startswith("video/"):
        return f'<video controls preload=none src="{href}"></video>'
    return f'<a href="{href}">{html.escape(a["name"] or "attachment")}</a>'


def build(root, log=print):
    root = Path(root)
    out = root / "html"
    out.mkdir(exist_ok=True)
    idx = store.open_index(root)
    links = []
    for c in threads.listing(root):
        name = hashlib.sha1(c["guid"].encode()).hexdigest()[:16] + ".html"
        parts = []
        for m in idx.execute("SELECT * FROM messages WHERE chat_guid=? ORDER BY date", (c["guid"],)):
            when = time.strftime("%Y-%m-%d %H:%M", time.localtime(m["date"])) if m["date"] else ""
            who = "Me" if m["is_from_me"] else (m["sender"] or "")
            atts = "".join(_attachment(a) for a in
                           idx.execute("SELECT * FROM attachments WHERE message_guid=?", (m["guid"],)))
            text = html.escape(m["text"] or "").replace("￼", "").replace("\n", "<br>")
            parts.append(f'<div class="m{" me" if m["is_from_me"] else ""}">'
                         f'<div class=t>{html.escape(who)} · {when}</div>{text}{atts}</div>')
        (out / name).write_text(_page(c["title"], "".join(parts)), encoding="utf-8")
        links.append(f'<li><a href="{name}">{html.escape(c["title"])}</a> '
                     f'<span class=t>{c["n"]} messages, last {threads.fmt_date(c["last"])}</span></li>')
    (out / "index.html").write_text(_page("iMessage archive", "<ul>" + "".join(links) + "</ul>"), encoding="utf-8")
    idx.close()
    log(f"Wrote {len(links)} conversations to {out / 'index.html'}")
    return out / "index.html"
