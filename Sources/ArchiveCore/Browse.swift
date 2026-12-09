import CryptoKit
import Foundation

/// Plain HTML pages generated from the cumulative archive, one per conversation.
public extension Archive {
    private static let css = """
        body{font:15px -apple-system,sans-serif;max-width:760px;margin:2em auto;padding:0 1em}
        .m{margin:.4em 0;padding:.5em .8em;border-radius:12px;background:#e9e9eb;width:fit-content;max-width:75%}
        .me{background:#0b84fe;color:#fff;margin-left:auto}.t{font-size:11px;opacity:.7}
        img,video{max-width:320px;display:block;border-radius:8px}a{color:inherit}
        """

    var htmlIndex: URL { root.appendingPathComponent("html/index.html") }

    /// The page for one conversation.
    func page(forChat guid: String) -> URL {
        let digest = SHA256.hash(data: Data(guid.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("html/\(digest).html")
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func wrap(_ title: String, _ body: String) -> String {
        "<!doctype html><meta charset=utf-8><title>\(escape(title))</title><style>\(css)</style>"
            + "<h1>\(escape(title))</h1>\(body)"
    }

    private static func attachmentHTML(_ a: Row) -> String {
        let name = escape(a.str("name") ?? "attachment")
        guard let blob = a.str("blob") else { return "<i>[attachment not archived: \(name)]</i>" }
        let href = "../" + blob
        let mime = a.str("mime") ?? ""
        if mime.hasPrefix("image/") { return "<a href=\"\(href)\"><img loading=lazy src=\"\(href)\"></a>" }
        if mime.hasPrefix("video/") { return "<video controls preload=none src=\"\(href)\"></video>" }
        return "<a href=\"\(href)\">\(name)</a>"
    }

    /// Rebuild every page. Returns the index page.
    @discardableResult
    func buildHTML(log: (String) -> Void = { _ in }) throws -> URL {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("html"),
                                                withIntermediateDirectories: true)
        let idx = try index()
        var links = ""
        let all = try threads()
        for t in all {
            var body = ""
            try idx.each("SELECT * FROM messages WHERE chat_guid=? ORDER BY date", [.text(t.guid)]) { m in
                let mine = m.int("is_from_me") != 0
                let when = m.dbl("date").map { Formats.minute.string(from: Date(timeIntervalSince1970: $0)) } ?? ""
                let who = mine ? "Me" : (m.str("sender") ?? "")
                var atts = ""
                try idx.each("SELECT * FROM attachments WHERE message_guid=?", [.opt(m.str("guid"))]) { a in
                    atts += Archive.attachmentHTML(a)
                }
                let text = Archive.escape(m.str("text") ?? "")
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\n", with: "<br>")
                body += "<div class=\"m\(mine ? " me" : "")\"><div class=t>\(Archive.escape(who)) · \(when)</div>"
                    + "\(text)\(atts)</div>"
            }
            let url = page(forChat: t.guid)
            try Archive.wrap(t.title, body).write(to: url, atomically: true, encoding: .utf8)
            links += "<li><a href=\"\(url.lastPathComponent)\">\(Archive.escape(t.title))</a> "
                + "<span class=t>\(t.messages) messages, last \(t.lastDate)</span></li>"
        }
        try Archive.wrap("iMessage archive", "<ul>\(links)</ul>").write(to: htmlIndex, atomically: true, encoding: .utf8)
        log("Wrote \(all.count) conversations to \(htmlIndex.path)")
        return htmlIndex
    }
}
