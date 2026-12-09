// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "iMessageArchive",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ArchiveCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "iMessageArchive", dependencies: ["ArchiveCore"]),
        .testTarget(name: "ArchiveCoreTests", dependencies: ["ArchiveCore"]),
    ]
)
