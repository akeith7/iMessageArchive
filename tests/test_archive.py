import sqlite3
import struct

import pytest

from imarchive import browse, deleter, source, store, threads

NS = 10**9


def body(text):
    b = text.encode()
    return b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x08NSString\x01\x94\x84\x01+" + bytes([len(b)]) + b + b"\x86"


@pytest.fixture
def mac(tmp_path):
    home = tmp_path / "home"
    att = home / "Library/Messages/Attachments"
    att.mkdir(parents=True)
    (att / "cat.jpg").write_bytes(b"jpegdata" * 100)
    db = home / "Library/Messages/chat.db"
    con = sqlite3.connect(db)
    con.executescript("""
    CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
    CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT);
    CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INT,
        date INT, is_from_me INT, service TEXT);
    CREATE TABLE chat_message_join(chat_id INT, message_id INT);
    CREATE TABLE chat_handle_join(chat_id INT, handle_id INT);
    CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT,
        transfer_name TEXT, total_bytes INT);
    CREATE TABLE message_attachment_join(message_id INT, attachment_id INT);
    INSERT INTO handle VALUES(1,'+15550001'),(2,'bob@example.com');
    INSERT INTO chat VALUES(1,'iMessage;-;+15550001','+15550001',''),(2,'SMS;-;+15550001','+15550001',''),
                           (3,'iMessage;-;bob@example.com','bob@example.com','');
    INSERT INTO chat_handle_join VALUES(1,1),(2,1),(3,2);
    """)
    msgs = [(1, "m1", "hello pineapple", None, 1, 1), (2, "m2", None, body("decoded walrus"), 1, 1),
            (3, "m3", "green text", None, 1, 2), (4, "m4", "hi bob", None, 2, 3), (5, "m5", "photo", None, 2, 3),
            (6, "m6", "cloud only", None, 2, 3)]
    for rowid, guid, text, blob, handle, chat in msgs:
        con.execute("INSERT INTO message VALUES(?,?,?,?,?,?,?,?)",
                    (rowid, guid, text, blob, handle, 700000000 * NS + rowid, 0, "iMessage"))
        con.execute("INSERT INTO chat_message_join VALUES(?,?)", (chat, rowid))
    con.execute("INSERT INTO attachment VALUES(1,'a1','~/Library/Messages/Attachments/cat.jpg','image/jpeg','cat.jpg',800)")
    con.execute("INSERT INTO message_attachment_join VALUES(5,1)")
    con.commit()
    con.close()
    return home, db, tmp_path / "archive"


def add_cloud_only(db):
    con = sqlite3.connect(db)
    con.execute("INSERT INTO attachment VALUES(2,'a2','~/Library/Messages/Attachments/gone.mov','video/quicktime','gone.mov',5000)")
    con.execute("INSERT INTO message_attachment_join VALUES(6,2)")
    con.commit()
    con.close()


def remove_chat(db, guids):
    con = sqlite3.connect(db)
    for g in guids:
        con.execute("DELETE FROM chat_message_join WHERE chat_id=(SELECT ROWID FROM chat WHERE guid=?)", (g,))
    con.commit()
    con.close()


def quiet(*_):
    pass


def test_decode_and_dates():
    assert source.decode_attributed_body(body("héllo")) == "héllo"
    long = "x" * 300
    blob = b"NSString\x01\x94\x84\x01+\x81" + struct.pack("<H", 300) + long.encode()
    assert source.decode_attributed_body(blob) == long
    assert source.apple_date(700000000 * NS) == 700000000 + source.APPLE_EPOCH
    assert source.apple_date(700000000) == 700000000 + source.APPLE_EPOCH


def test_run_is_incremental_and_never_forgets(mac):
    home, db, root = mac
    r = store.run(root, db, home, log=quiet)
    assert r == {"messages_added": 6, "attachments_added": 1, "missing": 0}
    assert store.run(root, db, home, log=quiet)["messages_added"] == 0
    assert store.verify(root, db, home, deep=True, log=quiet) == ([], set())
    assert [x["text"] for x in threads.search(root, "walrus")] == ["decoded walrus"]
    assert threads.search(root, "pineapple", who="bob") == []
    remove_chat(db, ["iMessage;-;bob@example.com"])
    (home / "Library/Messages/Attachments/cat.jpg").unlink()
    con = sqlite3.connect(db)
    con.execute("DELETE FROM message WHERE ROWID IN (4,5,6)")
    con.execute("DELETE FROM attachment")
    con.commit()
    con.close()
    store.run(root, db, home, log=quiet)
    assert len(threads.search(root, "bob")) == 1
    assert store.verify(root, db, home, log=quiet)[0] == []
    page = browse.build(root, log=quiet)
    assert "bob@example.com" in page.read_text()
    assert len(list((root / "blobs").rglob("*.jpg"))) == 1


def test_verify_detects_damage_and_gaps(mac):
    home, db, root = mac
    add_cloud_only(db)
    assert store.run(root, db, home, log=quiet)["missing"] == 1
    problems, unsafe = store.verify(root, db, home, log=quiet)
    assert unsafe == {"iMessage;-;bob@example.com"} and len(problems) == 1
    blob = next((root / "blobs").rglob("*.jpg"))
    blob.write_bytes(b"bitrot")
    assert any("corrupt attachment" in p for p in store.verify(root, log=quiet)[0])
    snap = next((root / "snapshots").glob("*.db"))
    snap.write_bytes(snap.read_bytes() + b"x")
    assert any("corrupt snapshot" in p for p in store.verify(root, log=quiet)[0])
    con = sqlite3.connect(db)
    con.execute("INSERT INTO message VALUES(9,'m9','new',NULL,1,1,0,'iMessage')")
    con.execute("INSERT INTO chat_message_join VALUES(1,9)")
    con.commit()
    con.close()
    assert "iMessage;-;+15550001" in store.verify(root, db, home, log=quiet)[1]


def test_mark_checklist_and_delete(mac):
    home, db, root = mac
    add_cloud_only(db)
    store.run(root, db, home, log=quiet)
    assert len(threads.mark(root, "delete", everything=True)) == 3
    safe, blocked = threads.checklist(root, db, home, log=quiet)
    assert [r["identifier"] for r in blocked] == ["bob@example.com"]
    assert len(safe) == 2 and "Not safe yet" in (root / "safe-to-delete.md").read_text()

    jobs, skipped = deleter.plan(root, db, home)
    assert len(jobs) == 1 and sorted(jobs[0]["guids"]) == ["SMS;-;+15550001", "iMessage;-;+15550001"]
    assert jobs[0]["addresses"] == ["+15550001"] and skipped[0][1] == "not fully archived yet"

    calls = []
    assert deleter.delete(root, db, home, confirm=lambda _: "no", driver=calls.append, log=quiet) == []
    assert calls == []

    # A driver that deletes the wrong thread must stop the run.
    with pytest.raises(SystemExit, match="other thread"):
        deleter.delete(root, db, home, confirm=lambda _: "DELETE 1", wait=0, log=quiet,
                       driver=lambda a: remove_chat(db, ["iMessage;-;bob@example.com"]))
    with pytest.raises(SystemExit, match="could not confirm"):
        deleter.delete(root, db, home, confirm=lambda _: "DELETE 1", wait=0, driver=lambda a: None, log=quiet)

    done = deleter.delete(root, db, home, confirm=lambda _: "DELETE 1", wait=0, log=quiet,
                          driver=lambda a: remove_chat(db, ["iMessage;-;+15550001", "SMS;-;+15550001"]))
    assert len(done) == 1
    assert len(threads.search(root, "pineapple")) == 1
    assert deleter.plan(root, db, home)[0] == []


def test_keep_blocks_sibling_delete(mac):
    home, db, root = mac
    store.run(root, db, home, log=quiet)
    rows = {r["guid"]: r["id"] for r in threads.listing(root)}
    threads.mark(root, "delete", [rows["iMessage;-;+15550001"]])
    threads.mark(root, "keep", [rows["SMS;-;+15550001"]])
    jobs, skipped = deleter.plan(root, db, home)
    assert jobs == [] and "marked keep" in skipped[0][1]
