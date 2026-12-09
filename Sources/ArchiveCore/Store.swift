import CryptoKit
import Foundation

public struct RunResult: Equatable {
    public var messagesAdded = 0
    public var attachmentsAdded = 0
    public var missing = 0
    public var snapshot = ""
}

public struct VerifyResult {
    public var problems: [String] = []
    /// Chats with a message or attachment on this Mac that is not safely archived.
    public var unsafe: Set<String> = []
}

public func sha256(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let chunk: Data = try autoreleasepool { try handle.read(upToCount: 1 << 20) ?? Data() }
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// The archive on the drive.
///
///     snapshots/chat-<time>.db   every run's full copy of the Messages database
///     blobs/ab/<sha256>.<ext>    attachments, stored once by content
///     manifest.jsonl             checksum of every snapshot
///     archive.db                 cumulative index of everything ever seen
///     html/                      browsable pages
///
/// archive.db only grows. A message deleted from Messages later stays here.
public final class Archive {
    public let root: URL
    public let home: URL
    private let fm = FileManager.default

    public init(root: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        self.root = root
        self.home = home
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static let schema = """
        CREATE TABLE IF NOT EXISTS chats(guid TEXT PRIMARY KEY, identifier TEXT, display_name TEXT, participants TEXT);
        CREATE TABLE IF NOT EXISTS messages(guid TEXT PRIMARY KEY, chat_guid TEXT, sender TEXT, is_from_me INT,
            date REAL, text TEXT, service TEXT);
        CREATE INDEX IF NOT EXISTS messages_chat ON messages(chat_guid, date);
        CREATE TABLE IF NOT EXISTS attachments(guid TEXT PRIMARY KEY, message_guid TEXT, name TEXT, mime TEXT,
            src_path TEXT, size INT, sha256 TEXT, blob TEXT);
        CREATE INDEX IF NOT EXISTS attachments_message ON attachments(message_guid);
        CREATE TABLE IF NOT EXISTS src_files(path TEXT PRIMARY KEY, size INT, mtime REAL, sha256 TEXT, blob TEXT);
        CREATE TABLE IF NOT EXISTS selections(chat_guid TEXT PRIMARY KEY, action TEXT);
        CREATE TABLE IF NOT EXISTS runs(started REAL, snapshot TEXT, messages_added INT, attachments_added INT, missing INT);
        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(guid UNINDEXED, text);
        """

    func index() throws -> Database {
        let db = try Database(root.appendingPathComponent("archive.db").path)
        try db.exec(Archive.schema)
        return db
    }

    private func fileInfo(_ url: URL) -> (size: Int64, mtime: Double)? {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    /// Copy one attachment into the blob store, skipping files already seen unchanged.
    private func archiveFile(_ idx: Database, _ src: URL, _ info: (size: Int64, mtime: Double))
        throws -> (sha: String, blob: String, isNew: Bool) {
        if let row = try idx.query("SELECT * FROM src_files WHERE path=?", [.text(src.path)]).first,
           row.int("size") == info.size, row.dbl("mtime") == info.mtime,
           let blob = row.str("blob"), let sha = row.str("sha256"),
           fm.fileExists(atPath: root.appendingPathComponent(blob).path) {
            return (sha, blob, false)
        }
        let sha = try sha256(of: src)
        let ext = src.pathExtension.lowercased()
        let blob = "blobs/\(sha.prefix(2))/\(sha)" + (ext.isEmpty ? "" : ".\(ext)")
        let dest = root.appendingPathComponent(blob)
        var isNew = false
        if !fm.fileExists(atPath: dest.path) {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = dest.appendingPathExtension("part")
            try? fm.removeItem(at: tmp)
            try fm.copyItem(at: src, to: tmp)
            guard try sha256(of: tmp) == sha else {
                try? fm.removeItem(at: tmp)
                throw ArchiveError("Copy of \(src.path) did not match its checksum")
            }
            try fm.moveItem(at: tmp, to: dest)
            isNew = true
        }
        try idx.query("INSERT OR REPLACE INTO src_files VALUES(?,?,?,?,?)",
                      [.text(src.path), .int(info.size), .double(info.mtime), .text(sha), .text(blob)])
        return (sha, blob, isNew)
    }

    /// Take a snapshot and merge anything new into the archive.
    @discardableResult
    public func run(dbPath: String, log: (String) -> Void = { _ in }) throws -> RunResult {
        var result = RunResult()
        let started = Date()
        let snapshots = root.appendingPathComponent("snapshots")
        try fm.createDirectory(at: snapshots, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let base = "chat-" + stamp.string(from: started)
        var snap = snapshots.appendingPathComponent(base + ".db")
        var n = 1
        while fm.fileExists(atPath: snap.path) {
            n += 1
            snap = snapshots.appendingPathComponent("\(base)_\(n).db")
        }
        log("Copying the Messages database…")
        try Database(dbPath, readOnly: true).backup(to: snap.path)
        result.snapshot = snap.lastPathComponent
        let entry: [String: Any] = ["path": "snapshots/" + snap.lastPathComponent,
                                    "sha256": try sha256(of: snap),
                                    "size": fileInfo(snap)?.size ?? 0]
        var line = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        line.append(0x0A)
        let manifest = root.appendingPathComponent("manifest.jsonl")
        if let h = try? FileHandle(forWritingTo: manifest) {
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: line)
        } else {
            try line.write(to: manifest)
        }

        let idx = try index()
        let src = try Database(snap.path, readOnly: true)
        try idx.exec("BEGIN")
        try src.each(Source.chats) { c in
            try idx.query("INSERT OR REPLACE INTO chats VALUES(?,?,?,?)",
                          [.opt(c.str("guid")), .opt(c.str("chat_identifier")), .opt(c.str("display_name")),
                           .opt(c.str("participants"))])
        }
        var known = Set<String>()
        try idx.each("SELECT guid FROM messages") { known.insert($0.str("guid") ?? "") }
        log("Reading messages…")
        try src.each(Source.messages) { m in
            guard let guid = m.str("guid"), !known.contains(guid) else { return }
            let text = Source.messageText(m)
            let date = Source.appleDate(m.dbl("date"))
            try idx.query("INSERT INTO messages VALUES(?,?,?,?,?,?,?)",
                          [.text(guid), .opt(m.str("chat_guid")), .opt(m.str("sender")), .int(m.int("is_from_me")),
                           date.map { SQLValue.double($0) } ?? SQLValue.null, .text(text), .opt(m.str("service"))])
            if !text.isEmpty {
                try idx.query("INSERT INTO messages_fts VALUES(?,?)", [.text(guid), .text(text)])
            }
            result.messagesAdded += 1
        }
        log("Copying attachments…")
        try src.each(Source.attachments) { a in
            guard let guid = a.str("guid") else { return }
            let have = try idx.query("SELECT sha256 FROM attachments WHERE guid=?", [.text(guid)]).first
            let path = Source.resolveAttachment(a.str("filename"), home: home)
            if let path = path, let info = fileInfo(path) {
                let stored = try archiveFile(idx, path, info)
                if stored.isNew { result.attachmentsAdded += 1 }
                try idx.query("INSERT OR REPLACE INTO attachments VALUES(?,?,?,?,?,?,?,?)",
                              [.text(guid), .opt(a.str("message_guid")), .opt(a.str("transfer_name")),
                               .opt(a.str("mime_type")), .text(path.path), .int(info.size),
                               .text(stored.sha), .text(stored.blob)])
            } else if have?.str("sha256") == nil {
                result.missing += 1
                try idx.query("INSERT OR REPLACE INTO attachments VALUES(?,?,?,?,?,?,NULL,NULL)",
                              [.text(guid), .opt(a.str("message_guid")), .opt(a.str("transfer_name")),
                               .opt(a.str("mime_type")), .opt(a.str("filename")), .int(a.int("total_bytes"))])
            }
        }
        try idx.query("INSERT INTO runs VALUES(?,?,?,?,?)",
                      [.double(started.timeIntervalSince1970), .text(result.snapshot), .int(Int64(result.messagesAdded)),
                       .int(Int64(result.attachmentsAdded)), .int(Int64(result.missing))])
        try idx.exec("COMMIT")
        log("Snapshot \(result.snapshot): \(result.messagesAdded) new messages, \(result.attachmentsAdded) new attachments.")
        if result.missing > 0 {
            log("WARNING: \(result.missing) attachments are not downloaded on this Mac and were not archived. "
                + "Set Messages attachments to Download All, wait for sync, and run again.")
        }
        return result
    }

    /// Check the archive is intact and, given the live database, complete.
    public func verify(dbPath: String? = nil, deep: Bool = false, log: (String) -> Void = { _ in }) throws -> VerifyResult {
        var result = VerifyResult()
        let idx = try index()
        if try idx.query("PRAGMA integrity_check").first?.str("integrity_check") != "ok" {
            result.problems.append("archive.db failed its integrity check")
        }
        log("Checking snapshots…")
        let manifest = root.appendingPathComponent("manifest.jsonl")
        if let text = try? String(contentsOf: manifest, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let e = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let path = e["path"] as? String, let sum = e["sha256"] as? String else { continue }
                let url = root.appendingPathComponent(path)
                if !fm.fileExists(atPath: url.path) {
                    result.problems.append("missing snapshot \(path)")
                } else if try sha256(of: url) != sum {
                    result.problems.append("corrupt snapshot \(path)")
                }
            }
        }
        log("Checking attachments…")
        var checked: [String: String?] = [:]
        try idx.each("""
            SELECT a.blob, a.sha256, a.name, m.chat_guid FROM attachments a
            LEFT JOIN messages m ON m.guid = a.message_guid
            """) { a in
            var bad: String?
            if let blob = a.str("blob") {
                if let seen = checked[blob] {
                    bad = seen
                } else {
                    let url = root.appendingPathComponent(blob)
                    if !fm.fileExists(atPath: url.path) {
                        bad = "missing attachment file \(blob)"
                    } else if try sha256(of: url) != a.str("sha256") {
                        bad = "corrupt attachment file \(blob)"
                    }
                    checked[blob] = bad
                    if let bad = bad { result.problems.append(bad) }
                }
            } else {
                bad = "attachment never archived: \(a.str("name") ?? "unnamed")"
                result.problems.append(bad!)
            }
            if bad != nil, let chat = a.str("chat_guid") { result.unsafe.insert(chat) }
        }
        if let dbPath = dbPath {
            log("Comparing with Messages on this Mac…")
            let live = try Database(dbPath, readOnly: true)
            var known = Set<String>()
            try idx.each("SELECT guid FROM messages") { known.insert($0.str("guid") ?? "") }
            try live.each(Source.messageGuids) { m in
                guard let guid = m.str("guid"), !known.contains(guid) else { return }
                result.problems.append("message on this Mac is not archived yet: \(guid)")
                if let chat = m.str("chat_guid") { result.unsafe.insert(chat) }
            }
            try live.each(Source.attachments) { a in
                let name = a.str("transfer_name") ?? "unnamed"
                guard let row = try idx.query("""
                    SELECT a.sha256, m.chat_guid FROM attachments a
                    LEFT JOIN messages m ON m.guid = a.message_guid WHERE a.guid=?
                    """, [.opt(a.str("guid"))]).first else {
                    result.problems.append("attachment on this Mac is not archived yet: \(name)")
                    return
                }
                if deep, let sum = row.str("sha256"),
                   let path = Source.resolveAttachment(a.str("filename"), home: home), fileInfo(path) != nil,
                   try sha256(of: path) != sum {
                    result.problems.append("attachment changed since it was archived: \(name)")
                    if let chat = row.str("chat_guid") { result.unsafe.insert(chat) }
                }
            }
        }
        log(result.problems.isEmpty ? "Archive verified: no problems found."
                                    : "Verify found \(result.problems.count) problems.")
        return result
    }
}
