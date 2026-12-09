"""Command line entry point."""
import argparse
import os
import sys
import time

from . import browse, deleter, image, source, store, threads


def main(argv=None):
    p = argparse.ArgumentParser(prog="imarchive", description=__doc__)
    p.add_argument("--archive", default=os.environ.get("IMARCHIVE"),
                   help="Path to the encrypted .sparsebundle on the drive (or a plain folder). Env: IMARCHIVE")
    p.add_argument("--db", default=str(source.DEFAULT_DB), help="Messages database to read")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("init", help="Create the encrypted archive image")
    s.add_argument("--size", default="2t", help="Maximum size the image may grow to")
    sub.add_parser("run", help="Archive everything new")
    s = sub.add_parser("verify", help="Check the archive is intact and complete")
    s.add_argument("--deep", action="store_true", help="Also re-hash attachments on this Mac")
    sub.add_parser("browse", help="Build the HTML pages")
    s = sub.add_parser("search", help="Full-text search")
    s.add_argument("query")
    s.add_argument("--who")
    sub.add_parser("threads", help="List conversations, largest first")
    s = sub.add_parser("mark", help="Mark threads to delete from or keep in iCloud")
    s.add_argument("action", choices=["delete", "keep", "clear"])
    s.add_argument("ids", nargs="*", type=int)
    s.add_argument("--older-than", type=int, metavar="DAYS", help="Threads with no activity in this many days")
    s.add_argument("--min-mb", type=float, help="Threads with at least this much attachment data")
    s.add_argument("--all", action="store_true")
    s = sub.add_parser("checklist", help="Verify, then list marked threads that are safe to delete")
    s.add_argument("--deep", action="store_true")
    s = sub.add_parser("delete", help="Delete marked, verified threads from Messages and iCloud")
    s.add_argument("--deep", action="store_true")
    s.add_argument("--limit", type=int, help="Delete at most this many threads")
    s.add_argument("--dry-run", action="store_true", help="Only show what would be deleted")
    a = p.parse_args(argv)
    if not a.archive:
        p.error("--archive (or IMARCHIVE) is required")

    if a.cmd == "init":
        if image.is_image(a.archive):
            image.create(a.archive, a.size)
        else:
            os.makedirs(a.archive, exist_ok=True)
        print(f"Created {a.archive}")
        return 0
    with image.open_archive(a.archive) as root:
        if a.cmd == "run":
            store.run(root, a.db)
            browse.build(root)
        elif a.cmd == "verify":
            problems, _ = store.verify(root, a.db, deep=a.deep)
            for line in problems[:200]:
                print(" -", line)
            return 1 if problems else 0
        elif a.cmd == "browse":
            browse.build(root)
        elif a.cmd == "search":
            for r in threads.search(root, a.query, a.who):
                when = time.strftime("%Y-%m-%d %H:%M", time.localtime(r["date"])) if r["date"] else ""
                print(f"{when}  [{threads.title(r)}]  {'Me' if r['is_from_me'] else r['sender']}: {r['text']}")
        elif a.cmd == "threads":
            for r in threads.listing(root):
                print(threads.fmt_row(r))
        elif a.cmd == "mark":
            for r in threads.mark(root, a.action, a.ids, a.older_than, a.min_mb, a.all):
                print(f"{a.action}: {r['title']}")
        elif a.cmd == "checklist":
            threads.checklist(root, a.db, deep=a.deep)
        elif a.cmd == "delete":
            if a.dry_run:
                jobs, skipped = deleter.plan(root, a.db, deep=a.deep)
                for j in jobs:
                    print(f"would delete: {j['title']} ({j['messages']} messages)")
                for r, why in skipped:
                    print(f"would skip: {r['title']}: {why}")
            else:
                deleter.delete(root, a.db, deep=a.deep, limit=a.limit)
    return 0


if __name__ == "__main__":
    sys.exit(main())
