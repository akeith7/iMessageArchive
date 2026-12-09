import Foundation
import SQLite3

public struct ArchiveError: Error, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum SQLValue {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    public static func opt(_ s: String?) -> SQLValue { s.map { .text($0) } ?? .null }
}

public typealias Row = [String: SQLValue]

public extension Dictionary where Key == String, Value == SQLValue {
    func str(_ key: String) -> String? {
        if case .text(let v)? = self[key] { return v }
        return nil
    }
    func int(_ key: String) -> Int64 {
        switch self[key] {
        case .int(let v)?: return v
        case .double(let v)?: return Int64(v)
        default: return 0
        }
    }
    func dbl(_ key: String) -> Double? {
        switch self[key] {
        case .int(let v)?: return Double(v)
        case .double(let v)?: return v
        default: return nil
        }
    }
    func data(_ key: String) -> Data? {
        if case .blob(let v)? = self[key] { return v }
        return nil
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A thin wrapper over the SQLite that ships with macOS.
public final class Database {
    private var db: OpaquePointer?

    public init(_ path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let why = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw ArchiveError("Cannot open \(path): \(why)")
        }
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { sqlite3_close(db) }

    private var lastError: String { String(cString: sqlite3_errmsg(db)) }

    public func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ArchiveError(lastError) }
    }

    /// Run a statement, calling `body` for each row as it is read.
    public func each(_ sql: String, _ args: [SQLValue] = [], _ body: (Row) throws -> Void) throws {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw ArchiveError("\(lastError) in: \(sql)")
        }
        defer { sqlite3_finalize(st) }
        for (i, arg) in args.enumerated() {
            let n = Int32(i + 1)
            switch arg {
            case .null: sqlite3_bind_null(st, n)
            case .int(let v): sqlite3_bind_int64(st, n, v)
            case .double(let v): sqlite3_bind_double(st, n, v)
            case .text(let v): sqlite3_bind_text(st, n, v, -1, transient)
            case .blob(let v):
                v.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(st, n, raw.baseAddress, Int32(v.count), transient)
                }
            }
        }
        let count = sqlite3_column_count(st)
        var names: [String] = []
        for i in 0..<count { names.append(String(cString: sqlite3_column_name(st, i))) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw ArchiveError(lastError) }
            var row = Row()
            for i in 0..<count {
                let name = names[Int(i)]
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(st, i))
                case SQLITE_TEXT:
                    row[name] = .text(sqlite3_column_text(st, i).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    let size = Int(sqlite3_column_bytes(st, i))
                    if let p = sqlite3_column_blob(st, i), size > 0 {
                        row[name] = .blob(Data(bytes: p, count: size))
                    } else {
                        row[name] = .blob(Data())
                    }
                default: row[name] = .null
                }
            }
            try body(row)
        }
    }

    @discardableResult
    public func query(_ sql: String, _ args: [SQLValue] = []) throws -> [Row] {
        var rows: [Row] = []
        try each(sql, args) { rows.append($0) }
        return rows
    }

    /// Copy this database consistently, including its write-ahead log.
    public func backup(to path: String) throws {
        let dest = try Database(path)
        guard let b = sqlite3_backup_init(dest.db, "main", db, "main") else {
            throw ArchiveError("Snapshot failed: \(dest.lastError)")
        }
        let rc = sqlite3_backup_step(b, -1)
        sqlite3_backup_finish(b)
        guard rc == SQLITE_DONE else { throw ArchiveError("Snapshot failed with SQLite code \(rc)") }
    }
}
