import AppKit
import ArchiveCore
import SwiftUI

enum SortOrder: String, CaseIterable, Identifiable {
    case largest = "Largest first"
    case oldest = "Least recent first"
    case name = "Name"
    var id: String { rawValue }
}

typealias Report = @Sendable (String) -> Void

@MainActor
final class AppModel: ObservableObject {
    @Published var archivePath: String = UserDefaults.standard.string(forKey: "archivePath") ?? "" {
        didSet { UserDefaults.standard.set(archivePath, forKey: "archivePath") }
    }
    @Published var passphrase = ""
    @Published var root: URL?
    @Published var busy = false
    @Published var log: [String] = []
    @Published var threads: [ThreadInfo] = []
    @Published var sortOrder: SortOrder = .largest { didSet { sortThreads() } }
    @Published var hits: [SearchHit] = []
    @Published var plan: DeletePlan?

    // View state lives here rather than in @State properties. On macOS 27 the
    // Command Line Tools cannot compile @State without a full Xcode install.
    @Published var searchText = ""
    @Published var searchWho = ""
    @Published var selection = Set<String>()
    @Published var deleteOnlyFirst = true
    @Published var deleteConfirmation = ""

    let dbPath = Source.defaultDatabase
    private var mountedImage: URL?

    var isOpen: Bool { root != nil }

    func say(_ line: String) {
        log.append(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    /// Run work off the main thread, reporting progress and errors in the log.
    private func background<T>(_ work: @escaping @Sendable (Report) throws -> T,
                               then: @escaping @MainActor (T) -> Void = { _ in }) {
        busy = true
        let report: Report = { line in Task { @MainActor in self.say(line) } }
        Task.detached {
            var value: T?
            do { value = try work(report) } catch { report("Error: \(error.localizedDescription)") }
            let result = value
            await MainActor.run {
                self.busy = false
                if let result = result { then(result) }
            }
        }
    }

    private func withArchive<T>(_ work: @escaping @Sendable (Archive, Report) throws -> T,
                                then: @escaping @MainActor (T) -> Void = { _ in }) {
        guard let root = root else { return say("Open the archive first.") }
        background({ report in try work(try Archive(root: root), report) }, then: then)
    }

    // MARK: Opening and closing

    func chooseArchive() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "Choose the archive image (.sparsebundle) on your external drive"
        if panel.runModal() == .OK, let url = panel.url { archivePath = url.path }
    }

    func createArchive() {
        guard !passphrase.isEmpty else { return say("Enter a passphrase first. There is no way to recover it if you forget it.") }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "iMessageArchive.sparsebundle"
        panel.message = "Choose where on the external drive to create the encrypted archive"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let secret = passphrase
        background({ report in
            report("Creating encrypted archive…")
            try DiskImage.create(at: url, passphrase: secret)
            report("Created \(url.path)")
        }, then: { _ in
            self.archivePath = url.path
            self.open()
        })
    }

    func open() {
        guard !archivePath.isEmpty else { return say("Choose or create an archive first.") }
        let url = URL(fileURLWithPath: archivePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return say("\(url.path) was not found. Is the drive connected?")
        }
        let secret = passphrase
        let encrypted = DiskImage.isImage(url)
        background({ report -> URL in
            if encrypted { return try DiskImage.attach(url, passphrase: secret) }
            report("Note: this is a plain folder, so the archive is not encrypted.")
            return url
        }, then: { opened in
            self.mountedImage = encrypted ? opened : nil
            self.root = opened
            self.passphrase = ""
            self.say("Archive open at \(opened.path)")
            self.reloadThreads()
        })
    }

    func close() {
        if let mounted = mountedImage { DiskImage.detach(mounted) }
        mountedImage = nil
        root = nil
        threads = []
        hits = []
    }

    // MARK: Archive

    func runArchive() {
        let db = dbPath
        withArchive({ archive, report -> URL in
            try archive.run(dbPath: db, log: report)
            return try archive.buildHTML(log: report)
        }, then: { _ in self.reloadThreads() })
    }

    func verify(deep: Bool) {
        let db = dbPath
        withArchive({ archive, report in
            let result = try archive.verify(dbPath: db, deep: deep, log: report)
            for problem in result.problems.prefix(100) { report(" - " + problem) }
        })
    }

    func openInBrowser(_ chatGuid: String? = nil) {
        guard let root = root, let archive = try? Archive(root: root) else { return }
        let url = chatGuid.map { archive.page(forChat: $0) } ?? archive.htmlIndex
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            say("No pages yet. Run the archive first.")
        }
    }

    // MARK: Search and threads

    func search() {
        let text = searchText, who = searchWho
        withArchive({ archive, _ in try archive.search(text, who: who) }, then: { found in self.hits = found })
    }

    func reloadThreads() {
        withArchive({ archive, _ in try archive.threads() }, then: { loaded in
            self.threads = loaded
            self.sortThreads()
        })
    }

    private func sortThreads() {
        switch sortOrder {
        case .largest: threads.sort { ($0.bytes, $0.messages) > ($1.bytes, $1.messages) }
        case .oldest: threads.sort { ($0.last ?? 0) < ($1.last ?? 0) }
        case .name: threads.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
    }

    func mark(_ action: String?) {
        let list = Array(selection)
        withArchive({ archive, _ in try archive.mark(action, guids: list) }, then: { _ in self.reloadThreads() })
    }

    // MARK: Deleting from Messages

    func prepareDelete() {
        let db = dbPath
        withArchive({ archive, report -> DeletePlan in
            report("Verifying the archive before deleting anything…")
            return try Deleter.plan(archive, dbPath: db)
        }, then: { made in
            self.deleteOnlyFirst = true
            self.deleteConfirmation = ""
            self.plan = made
        })
    }

    func delete(_ jobs: [DeleteJob]) {
        let db = dbPath
        withArchive({ archive, report in
            let done = try Deleter.delete(archive, jobs: jobs, dbPath: db, log: report)
            report("Deleted \(done.count) of \(jobs.count) threads from Messages.")
        }, then: { _ in self.reloadThreads() })
    }
}
