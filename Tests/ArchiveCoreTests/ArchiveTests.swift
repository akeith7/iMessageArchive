import XCTest
@testable import ArchiveCore

final class ArchiveTests: XCTestCase {
    var tmp: URL!
    var home: URL!
    var db: String!
    var archive: Archive!

    let bob = "iMessage;-;bob@example.com"
    let aliceBlue = "iMessage;-;+15550001"
    let aliceGreen = "SMS;-;+15550001"

    func body(_ text: String) -> Data {
        var d = Data([0x04, 0x0B]) + Data("streamtyped".utf8) + Data([0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x08])
        d += Data("NSString".utf8) + Data([0x01, 0x94, 0x84, 0x01, 0x2B, UInt8(text.utf8.count)]) + Data(text.utf8)
        d.append(0x86)
        return d
    }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("imarchive-" + UUID().uuidString)
        home = tmp.appendingPathComponent("home")
        let attachments = home.appendingPathComponent("Library/Messages/Attachments")
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 800).write(to: attachments.appendingPathComponent("cat.jpg"))
        db = home.appendingPathComponent("Library/Messages/chat.db").path
        let con = try Database(db)
        try con.exec("""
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
            INSERT INTO attachment VALUES(1,'a1','~/Library/Messages/Attachments/cat.jpg','image/jpeg','cat.jpg',800);
            INSERT INTO message_attachment_join VALUES(5,1);
            """)
        let messages: [(Int64, String, String?, Data?, Int64, Int64)] = [
            (1, "m1", "hello pineapple", nil, 1, 1), (2, "m2", nil, body("decoded walrus"), 1, 1),
            (3, "m3", "green text", nil, 1, 2), (4, "m4", "hi bob", nil, 2, 3), (5, "m5", "photo", nil, 2, 3),
            (6, "m6", "cloud only", nil, 2, 3),
        ]
        for m in messages {
            let blob: SQLValue = m.3.map { SQLValue.blob($0) } ?? SQLValue.null
            try con.query("INSERT INTO message VALUES(?,?,?,?,?,?,0,'iMessage')",
                          [.int(m.0), .text(m.1), .opt(m.2), blob, .int(m.4), .int(700_000_000_000_000_000 + m.0)])
            try con.query("INSERT INTO chat_message_join VALUES(?,?)", [.int(m.5), .int(m.0)])
        }
        archive = try Archive(root: tmp.appendingPathComponent("archive"), home: home)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    func sql(_ statement: String) throws {
        try Database(db).exec(statement)
    }

    func addCloudOnlyAttachment() throws {
        try sql("""
            INSERT INTO attachment VALUES(2,'a2','~/Library/Messages/Attachments/gone.mov','video/quicktime','gone.mov',5000);
            INSERT INTO message_attachment_join VALUES(6,2);
            """)
    }

    func removeChat(_ guids: [String]) throws {
        for g in guids {
            try sql("DELETE FROM chat_message_join WHERE chat_id=(SELECT ROWID FROM chat WHERE guid='\(g)')")
        }
    }

    func files(under folder: String) -> [URL] {
        let e = FileManager.default.enumerator(at: archive.root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        return (e?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
    }

    func testDecodeAndDates() {
        XCTAssertEqual(Source.decodeAttributedBody(body("héllo")), "héllo")
        let long = String(repeating: "x", count: 300)
        let blob = Data("NSString".utf8) + Data([0x01, 0x94, 0x84, 0x01, 0x2B, 0x81, 0x2C, 0x01]) + Data(long.utf8)
        XCTAssertEqual(Source.decodeAttributedBody(blob), long)
        XCTAssertNil(Source.decodeAttributedBody(Data("nothing here".utf8)))
        XCTAssertEqual(Source.appleDate(700_000_000_000_000_000), 700_000_000 + Source.appleEpoch)
        XCTAssertEqual(Source.appleDate(700_000_000), 700_000_000 + Source.appleEpoch)
    }

    func testRunIsIncrementalAndNeverForgets() throws {
        let first = try archive.run(dbPath: db)
        XCTAssertEqual([first.messagesAdded, first.attachmentsAdded, first.missing], [6, 1, 0])
        XCTAssertEqual(try archive.run(dbPath: db).messagesAdded, 0)
        let check = try archive.verify(dbPath: db, deep: true)
        XCTAssertEqual(check.problems, [])
        XCTAssertTrue(check.unsafe.isEmpty)
        XCTAssertEqual(try archive.search("walrus").map { $0.text }, ["decoded walrus"])
        XCTAssertTrue(try archive.search("pineapple", who: "bob").isEmpty)
        XCTAssertTrue(try archive.search("\"unbalanced (quote").isEmpty)

        try removeChat([bob])
        try sql("DELETE FROM message WHERE ROWID IN (4,5,6); DELETE FROM attachment;")
        try FileManager.default.removeItem(at: home.appendingPathComponent("Library/Messages/Attachments/cat.jpg"))
        try archive.run(dbPath: db)
        XCTAssertEqual(try archive.search("bob").count, 1)
        XCTAssertEqual(try archive.verify(dbPath: db).problems, [])
        let index = try archive.buildHTML()
        XCTAssertTrue(try String(contentsOf: index, encoding: .utf8).contains("bob@example.com"))
        let page = try String(contentsOf: archive.page(forChat: bob), encoding: .utf8)
        XCTAssertTrue(page.contains("hi bob") && page.contains("<img"))
        XCTAssertEqual(files(under: "blobs").count, 1)
        XCTAssertEqual(files(under: "snapshots").count, 3)
    }

    func testVerifyDetectsDamageAndGaps() throws {
        try addCloudOnlyAttachment()
        XCTAssertEqual(try archive.run(dbPath: db).missing, 1)
        let gaps = try archive.verify(dbPath: db)
        XCTAssertEqual(gaps.unsafe, [bob])
        XCTAssertEqual(gaps.problems.count, 1)

        try Data("bitrot".utf8).write(to: files(under: "blobs")[0])
        XCTAssertTrue(try archive.verify().problems.contains { $0.contains("corrupt attachment") })
        let snapshot = files(under: "snapshots")[0]
        try (try Data(contentsOf: snapshot) + Data([1])).write(to: snapshot)
        XCTAssertTrue(try archive.verify().problems.contains { $0.contains("corrupt snapshot") })

        try sql("INSERT INTO message VALUES(9,'m9','new',NULL,1,1,0,'iMessage'); INSERT INTO chat_message_join VALUES(1,9);")
        XCTAssertTrue(try archive.verify(dbPath: db).unsafe.contains(aliceBlue))
    }

    func testMarkPlanAndDelete() throws {
        try addCloudOnlyAttachment()
        try archive.run(dbPath: db)
        try archive.mark("delete", guids: try archive.threads().map { $0.guid })
        XCTAssertEqual(try archive.threads().filter { $0.action == "delete" }.count, 3)

        let plan = try Deleter.plan(archive, dbPath: db)
        XCTAssertEqual(plan.jobs.count, 1)
        XCTAssertEqual(plan.jobs[0].guids.sorted(), [aliceGreen, aliceBlue].sorted())
        XCTAssertEqual(plan.jobs[0].addresses, ["+15550001"])
        XCTAssertEqual(plan.jobs[0].messages, 3)
        XCTAssertEqual(plan.skipped.map { $0.reason }, ["not fully archived yet"])

        // A driver that deletes the wrong thread must stop the run.
        XCTAssertThrowsError(try Deleter.delete(archive, jobs: plan.jobs, dbPath: db, wait: 0,
                                                driver: { _ in try self.removeChat([self.bob]) })) {
            XCTAssertTrue($0.localizedDescription.contains("other thread"))
        }
        XCTAssertThrowsError(try Deleter.delete(archive, jobs: plan.jobs, dbPath: db, wait: 0, driver: { _ in })) {
            XCTAssertTrue($0.localizedDescription.contains("could not confirm"))
        }

        let done = try Deleter.delete(archive, jobs: plan.jobs, dbPath: db, wait: 0,
                                      driver: { _ in try self.removeChat([self.aliceBlue, self.aliceGreen]) })
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(try archive.search("pineapple").count, 1)
        XCTAssertTrue(try Deleter.plan(archive, dbPath: db).jobs.isEmpty)
    }

    func testKeepBlocksSiblingDelete() throws {
        try archive.run(dbPath: db)
        try archive.mark("delete", guids: [aliceBlue])
        try archive.mark("keep", guids: [aliceGreen])
        let plan = try Deleter.plan(archive, dbPath: db)
        XCTAssertTrue(plan.jobs.isEmpty)
        XCTAssertTrue(plan.skipped[0].reason.contains("marked keep"))
        try archive.mark(nil, guids: [aliceGreen])
        XCTAssertEqual(try Deleter.plan(archive, dbPath: db).jobs.count, 1)
    }
}
