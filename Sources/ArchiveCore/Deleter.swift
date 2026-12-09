import Foundation

/// One conversation as Messages shows it: possibly an iMessage and an SMS chat merged.
public struct DeleteJob: Identifiable {
    public var id: String { guids.joined(separator: "|") }
    public let title: String
    public let guids: [String]
    public let addresses: [String]
    public let messages: Int
}

public struct SkippedThread: Identifiable {
    public var id: String { thread.guid }
    public let thread: ThreadInfo
    public let reason: String
}

public struct DeletePlan: Identifiable {
    public let id = UUID()
    public var jobs: [DeleteJob] = []
    public var skipped: [SkippedThread] = []
}

/// Delete chosen threads from Messages (and so from iCloud) by driving the app.
///
/// Apple has no supported way to delete conversations, so this opens each thread
/// in Messages and uses the "Delete Conversation" menu item through System Events.
/// It needs Accessibility and Automation permission.
///
/// Safeguards:
///  * only threads marked `delete` that pass a fresh verify are touched
///  * Messages shows iMessage and SMS with the same person as one conversation,
///    so every chat that shares the identifier must be safe, and none marked keep
///  * group chats are skipped unless their participant list is unique
///  * after each deletion the live database is re-read; if the target did not
///    disappear, or any other thread lost messages, the run stops at once
public enum Deleter {
    static let script = """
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
        """

    /// Open the conversation with these addresses in Messages and delete it.
    public static func driveMessages(_ addresses: [String]) throws {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "@.")
        let list = addresses.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
        try Shell.run("/usr/bin/open", ["sms://open?addresses=" + list.joined(separator: ",")])
        Thread.sleep(forTimeInterval: 2)
        try Shell.run("/usr/bin/osascript", ["-e", script])
    }

    /// Work out which marked threads can be deleted now, and why the others cannot.
    public static func plan(_ archive: Archive, dbPath: String, deep: Bool = false) throws -> DeletePlan {
        let unsafe = try archive.verify(dbPath: dbPath, deep: deep).unsafe
        let rows = try archive.threads()
        let live = try Source.liveCounts(dbPath)
        var byIdentifier: [String: [ThreadInfo]] = [:]
        var byPeople: [String: Set<String>] = [:]
        for r in rows {
            byIdentifier[r.identifier, default: []].append(r)
            if live[r.guid] != nil { byPeople[r.participants, default: []].insert(r.identifier) }
        }
        var plan = DeletePlan()
        var seen = Set<String>()
        for r in rows where r.action == "delete" && !seen.contains(r.identifier) {
            seen.insert(r.identifier)
            let group = byIdentifier[r.identifier] ?? [r]
            let people = r.participants.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var why: String?
            if !group.contains(where: { (live[$0.guid] ?? 0) > 0 }) {
                why = "already gone from Messages"
            } else if group.contains(where: { unsafe.contains($0.guid) }) {
                why = "not fully archived yet"
            } else if group.contains(where: { $0.action == "keep" }) {
                why = "shares a conversation with a thread marked keep"
            } else if people.isEmpty {
                why = "no participants recorded"
            } else if people.count > 1 && (byPeople[r.participants]?.count ?? 0) > 1 {
                why = "another group has the same participants, delete this one by hand"
            }
            if let why = why {
                plan.skipped.append(SkippedThread(thread: r, reason: why))
            } else {
                plan.jobs.append(DeleteJob(title: r.title, guids: group.map { $0.guid }, addresses: people,
                                           messages: group.reduce(0) { $0 + $1.messages }))
            }
        }
        return plan
    }

    /// Delete the jobs one at a time, checking the live database after each.
    /// Throws, and touches nothing further, as soon as a result is unexpected.
    @discardableResult
    public static func delete(_ archive: Archive, jobs: [DeleteJob], dbPath: String, wait: TimeInterval = 30,
                              driver: ([String]) throws -> Void = Deleter.driveMessages,
                              log: (String) -> Void = { _ in }) throws -> [DeleteJob] {
        var done: [DeleteJob] = []
        for job in jobs {
            let before = try Source.liveCounts(dbPath)
            try driver(job.addresses)
            let deadline = Date().addingTimeInterval(wait)
            var after = try Source.liveCounts(dbPath)
            var gone = job.guids.allSatisfy { (after[$0] ?? 0) == 0 }
            while !gone && Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
                after = try Source.liveCounts(dbPath)
                gone = job.guids.allSatisfy { (after[$0] ?? 0) == 0 }
            }
            let others = before.filter { !job.guids.contains($0.key) && (after[$0.key] ?? 0) < $0.value }
            if !others.isEmpty {
                throw ArchiveError("STOPPED: deleting \(job.title) also removed messages from \(others.count) other "
                    + "thread(s). Check Recently Deleted in Messages. The archive still has everything.")
            }
            if !gone {
                throw ArchiveError("STOPPED: could not confirm that \(job.title) was deleted. Nothing further was touched.")
            }
            try archive.mark(nil, guids: job.guids)
            log("Deleted \(job.title)")
            done.append(job)
        }
        return done
    }
}
