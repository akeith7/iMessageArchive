import Foundation

/// Read-only access to the Messages database that macOS keeps on this Mac.
public enum Source {
    /// 2001-01-01 UTC as Unix time.
    public static let appleEpoch: Double = 978_307_200

    public static var defaultDatabase: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db").path
    }

    /// Convert a Messages timestamp to Unix seconds. Newer systems use nanoseconds.
    public static func appleDate(_ value: Double?) -> Double? {
        guard let value = value, value != 0 else { return nil }
        return (value > 1e11 ? value / 1e9 : value) + appleEpoch
    }

    /// Pull the plain text out of a serialized NSAttributedString.
    ///
    /// Since macOS Ventura the `text` column is often empty and the body only
    /// exists in this blob. This reads the first NSString in the typedstream.
    public static func decodeAttributedBody(_ blob: Data?) -> String? {
        guard let blob = blob, let marker = blob.range(of: Data("NSString".utf8)) else { return nil }
        let bytes = [UInt8](blob[marker.upperBound...])
        guard let plus = bytes.firstIndex(of: 0x2B), plus <= 8, plus + 1 < bytes.count else { return nil }
        var i = plus + 1
        var length = Int(bytes[i])
        if length == 0x81 {
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8
            i += 3
        } else if length == 0x82 {
            guard i + 4 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16 | Int(bytes[i + 4]) << 24
            i += 5
        } else {
            i += 1
        }
        let end = min(bytes.count, i + length)
        guard i <= end else { return nil }
        return String(decoding: bytes[i..<end], as: UTF8.self)
    }

    public static func messageText(_ row: Row) -> String {
        if let t = row.str("text"), !t.isEmpty { return t }
        return decodeAttributedBody(row.data("attributedBody")) ?? ""
    }

    /// Attachment paths are stored as ~/Library/Messages/Attachments/...
    public static func resolveAttachment(_ filename: String?, home: URL) -> URL? {
        guard let filename = filename, !filename.isEmpty else { return nil }
        if filename.hasPrefix("~/") { return home.appendingPathComponent(String(filename.dropFirst(2))) }
        return URL(fileURLWithPath: filename)
    }

    static let chats = """
        SELECT c.guid, c.chat_identifier, c.display_name,
               (SELECT group_concat(h.id, ', ') FROM chat_handle_join j
                JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = c.ROWID) AS participants
        FROM chat c
        """

    static let messages = """
        SELECT m.guid, m.text, m.attributedBody, m.date, m.is_from_me, m.service, h.id AS sender,
               (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id
                WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
        FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
        """

    static let messageGuids = """
        SELECT m.guid,
               (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id
                WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
        FROM message m
        """

    static let attachments = """
        SELECT a.guid, a.filename, a.mime_type, a.transfer_name, a.total_bytes, m.guid AS message_guid
        FROM attachment a
        JOIN message_attachment_join j ON j.attachment_id = a.ROWID
        JOIN message m ON m.ROWID = j.message_id
        """

    /// Messages per chat as Messages currently sees them.
    public static func liveCounts(_ dbPath: String) throws -> [String: Int] {
        let db = try Database(dbPath, readOnly: true)
        var counts: [String: Int] = [:]
        try db.each("""
            SELECT c.guid, count(j.message_id) AS n FROM chat c
            LEFT JOIN chat_message_join j ON j.chat_id = c.ROWID GROUP BY c.guid
            """) { counts[$0.str("guid") ?? ""] = Int($0.int("n")) }
        return counts
    }
}
