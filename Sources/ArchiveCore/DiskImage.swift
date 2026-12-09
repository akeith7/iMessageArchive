import Foundation

public enum Shell {
    /// Run a program, optionally feeding it input, and return what it printed.
    @discardableResult
    public static func run(_ path: String, _ args: [String], input: Data? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin
        try process.run()
        if let input = input { stdin.fileHandleForWriting.write(input) }
        try? stdin.fileHandleForWriting.close()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let why = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ArchiveError("\(URL(fileURLWithPath: path).lastPathComponent) failed: \(why)")
        }
        return output
    }
}

/// Encrypted sparse disk images, through macOS hdiutil.
public enum DiskImage {
    public static func isImage(_ url: URL) -> Bool {
        ["sparsebundle", "sparseimage", "dmg"].contains(url.pathExtension.lowercased())
    }

    /// Create an AES-256 encrypted APFS sparse bundle. It only uses the space it needs.
    public static func create(at url: URL, passphrase: String, size: String = "2t") throws {
        guard !passphrase.isEmpty else { throw ArchiveError("A passphrase is required.") }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw ArchiveError("\(url.path) already exists.") }
        try Shell.run("/usr/bin/hdiutil",
                      ["create", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-size", size, "-encryption", "AES-256",
                       "-stdinpass", "-volname", "iMessageArchive", url.path],
                      input: Data(passphrase.utf8))
    }

    /// Mount the image and return where it was mounted.
    public static func attach(_ url: URL, passphrase: String) throws -> URL {
        let out = try Shell.run("/usr/bin/hdiutil", ["attach", "-stdinpass", "-nobrowse", "-plist", url.path],
                                input: Data(passphrase.utf8))
        let plist = try PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any]
        let entities = plist?["system-entities"] as? [[String: Any]] ?? []
        guard let point = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw ArchiveError("The image attached but no volume was mounted.")
        }
        return URL(fileURLWithPath: point)
    }

    public static func detach(_ mountPoint: URL) {
        _ = try? Shell.run("/usr/bin/hdiutil", ["detach", mountPoint.path])
    }
}
