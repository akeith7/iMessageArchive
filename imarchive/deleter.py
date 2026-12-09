"""Delete chosen threads from Messages (and so from iCloud) by driving the app.

Apple has no supported way to delete conversations, so this opens each thread
in Messages and uses the "Delete Conversation" menu item through System Events.
It needs Accessibility permission for the terminal that runs it.

Safeguards:
  * only threads marked `delete` that pass a fresh verify are touched
  * Messages shows iMessage and SMS with the same person as one conversation,
    so every chat that shares the identifier must be safe, and none marked keep
  * group chats are skipped unless their participant list is unique
  * after each deletion the live database is re-read; if the target did not
    disappear, or any other thread lost messages, the run stops at once
"""
import subprocess
import time
from urllib.parse import quote

from . import source, store, threads

APPLESCRIPT = '''
tell application "Messages" to activate
delay 1.5
tell application "System Events" to tell process "Messages"
  set found to false
  repeat with mb in menu bar items of menu bar 1
    repeat with mi in menu items of menu 1 of mb
      try
        if (name of mi as text) starts with "Delete Conversation" then
          click mi
          set found to true
          exit repeat
        end if
      end try
    end repeat
    if found then exit repeat
  end repeat
  if not found then error "Could not find the Delete Conversation menu item"
  delay 1
  try
    click button "Delete" of sheet 1 of window 1
  on error
    click (first button of window 1 whose name is "Delete")
  end try
end tell
'''


def drive_messages(addresses):
    """Open the conversation with these addresses and delete it. macOS only."""
    url = "sms://open?addresses=" + ",".join(quote(a, safe="@.") for a in addresses)
    subprocess.run(["open", url], check=True)
    time.sleep(2)
    subprocess.run(["osascript", "-e", APPLESCRIPT], check=True)


def live_counts(db_path):
    con = source.open_readonly(db_path)
    rows = con.execute("SELECT c.guid, count(j.message_id) FROM chat c LEFT JOIN chat_message_join j "
                       "ON j.chat_id = c.ROWID GROUP BY c.guid").fetchall()
    con.close()
    return {g: n for g, n in rows}


def plan(root, db_path, home=None, deep=False):
    """Return (jobs, skipped). A job is one Messages conversation: its chats and addresses."""
    problems, unsafe = store.verify(root, db_path, home, deep, log=lambda *_: None)
    rows = threads.listing(root)
    live = live_counts(db_path)
    by_ident, by_people = {}, {}
    for r in rows:
        by_ident.setdefault(r["identifier"], []).append(r)
        if r["guid"] in live:
            by_people.setdefault(r["participants"], set()).add(r["identifier"])
    jobs, skipped, seen = [], [], set()
    for r in rows:
        if r["action"] != "delete" or r["identifier"] in seen:
            continue
        seen.add(r["identifier"])
        group = by_ident[r["identifier"]]
        people = [p.strip() for p in (r["participants"] or "").split(",") if p.strip()]
        why = None
        if not any(g["guid"] in live for g in group):
            why = "already gone from Messages"
        elif any(g["guid"] in unsafe for g in group):
            why = "not fully archived yet"
        elif any(g["action"] == "keep" for g in group):
            why = "shares a conversation with a thread marked keep"
        elif not people:
            why = "no participants recorded"
        elif len(people) > 1 and len(by_people[r["participants"]]) > 1:
            why = "another group has the same participants, delete this one by hand"
        if why:
            skipped.append((r, why))
        else:
            jobs.append({"title": r["title"], "guids": [g["guid"] for g in group], "addresses": people,
                         "messages": sum(g["n"] for g in group)})
    return jobs, skipped


def delete(root, db_path, home=None, deep=False, limit=None, confirm=input, driver=drive_messages,
           wait=30, log=print):
    jobs, skipped = plan(root, db_path, home, deep)
    for r, why in skipped:
        log(f"Skipping {r['title']}: {why}")
    jobs = jobs[:limit] if limit else jobs
    if not jobs:
        log("Nothing to delete.")
        return []
    log("These threads will be deleted from Messages and from iCloud on every device:")
    for j in jobs:
        log(f"  {j['title']} ({j['messages']} messages)")
    phrase = f"DELETE {len(jobs)}"
    if confirm(f'This cannot be undone by this tool. Type "{phrase}" to continue: ').strip() != phrase:
        log("Cancelled. Nothing was deleted.")
        return []
    done = []
    for j in jobs:
        before = live_counts(db_path)
        driver(j["addresses"])
        deadline = time.time() + wait
        while True:
            after = live_counts(db_path)
            gone = all(after.get(g, 0) == 0 for g in j["guids"])
            if gone or time.time() > deadline:
                break
            time.sleep(1)
        others = [g for g, n in before.items() if g not in j["guids"] and after.get(g, 0) < n]
        if others:
            raise SystemExit(f"STOPPED: deleting {j['title']} also removed messages from {len(others)} other "
                             "thread(s). Check Recently Deleted in Messages. The archive still has everything.")
        if not gone:
            raise SystemExit(f"STOPPED: could not confirm that {j['title']} was deleted. Nothing further was touched.")
        idx = store.open_index(root)
        idx.executemany("DELETE FROM selections WHERE chat_guid=?", [(g,) for g in j["guids"]])
        idx.commit()
        idx.close()
        log(f"Deleted {j['title']}")
        done.append(j)
    return done
