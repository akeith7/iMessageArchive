import Foundation

public struct ThreadInfo: Identifiable, Hashable {
    public var id: String { guid }
    public let guid: String
    public let identifier: String
    public let participants: String
    public let title: String
    /// "delete", "keep" or nil.
    public let action: String?
    public let messages: Int
    public let last: Double?
    public let bytes: Int64

    public var lastDate: String { last.map { Formats.day.string(from: Date(timeIntervalSince1970: $0)) } ?? "-" }
    public var megabytes: String { String(format: "%.1f MB", Double(bytes) / 1e6) }
}

public struct SearchHit: Identifiable {
    public let id: String
    public let chatGuid: String
    public let chatTitle: String
    public let sender: String
    public let date: Double?
    public let text: String

    public var when: String { date.map { Formats.minute.string(from: Date(timeIntervalSince1970: $0)) } ?? "" }
}

public enum Formats {
    public static let day: DateFormatter = make("yyyy-MM-dd")
    public static let minute: DateFormatter = make("yyyy-MM-dd HH:mm")
    private static func make(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }
}

func chatTitle(_ row: Row) -> String {
    for key in ["display_name", "participants", "identifier", "guid"] {
        if let v = row.str(key), !v.isEmpty { return v }
    }
    return "Unknown"
}

public extension Archive {
    /// Every conversation in the archive, largest first.
    func threads() throws -> [ThreadInfo] {
        var out: [ThreadInfo] = []
        try index().each("""
            SELECT c.guid, c.identifier, c.display_name, c.participants, s.action,
                   (SELECT count(*) FROM messages m WHERE m.chat_guid = c.guid) AS n,
                   (SELECT max(date) FROM messages m WHERE m.chat_guid = c.guid) AS last,
                   (SELECT coalesce(sum(a.size), 0) FROM attachments a JOIN messages m ON m.guid = a.message_guid
                    WHERE m.chat_guid = c.guid) AS bytes
            FROM chats c LEFT JOIN selections s ON s.chat_guid = c.guid
            ORDER BY bytes DESC, n DESC
            """) { r in
            out.append(ThreadInfo(guid: r.str("guid") ?? "", identifier: r.str("identifier") ?? "",
                                  participants: r.str("participants") ?? "", title: chatTitle(r),
                                  action: r.str("action"), messages: Int(r.int("n")), last: r.dbl("last"),
                                  bytes: r.int("bytes")))
        }
        return out
    }

    /// Mark threads "delete" or "keep". Pass nil to clear the mark.
    func mark(_ action: String?, guids: [String]) throws {
        let idx = try index()
        try idx.exec("BEGIN")
        for guid in guids {
            if let action = action {
                try idx.query("INSERT OR REPLACE INTO selections VALUES(?,?)", [.text(guid), .text(action)])
            } else {
                try idx.query("DELETE FROM selections WHERE chat_guid=?", [.text(guid)])
            }
        }
        try idx.exec("COMMIT")
    }

    /// Full-text search. Every word must appear in the message.
    func search(_ text: String, who: String = "", limit: Int = 200) throws -> [SearchHit] {
        let terms = text.split(whereSeparator: { $0.isWhitespace })
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        guard !terms.isEmpty else { return [] }
        var sql = """
            SELECT m.guid AS mguid, m.date, m.is_from_me, m.sender, m.text,
                   c.guid, c.display_name, c.participants, c.identifier
            FROM messages_fts f JOIN messages m ON m.guid = f.guid LEFT JOIN chats c ON c.guid = m.chat_guid
            WHERE messages_fts MATCH ?
            """
        var args: [SQLValue] = [.text(terms.joined(separator: " "))]
        if !who.isEmpty {
            sql += " AND (c.participants LIKE ? OR c.display_name LIKE ? OR m.sender LIKE ?)"
            args += Array(repeating: SQLValue.text("%\(who)%"), count: 3)
        }
        sql += " ORDER BY m.date DESC LIMIT ?"
        args.append(.int(Int64(limit)))
        var hits: [SearchHit] = []
        try index().each(sql, args) { r in
            hits.append(SearchHit(id: r.str("mguid") ?? UUID().uuidString, chatGuid: r.str("guid") ?? "",
                                  chatTitle: chatTitle(r),
                                  sender: r.int("is_from_me") != 0 ? "Me" : (r.str("sender") ?? ""),
                                  date: r.dbl("date"), text: r.str("text") ?? ""))
        }
        return hits
    }
}
