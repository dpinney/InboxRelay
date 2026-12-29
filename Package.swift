// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "InboxRelay",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MailCore", targets: ["MailCore"]),
        .library(name: "MailIndex", targets: ["MailIndex"]),
        .library(name: "ArchiveLedger", targets: ["ArchiveLedger"]),
        .executable(name: "relay-check", targets: ["RelayCheck"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "MailCore"),
        .target(name: "ArchiveProbe", dependencies: ["CSQLite"]),
        .target(name: "MailIndex", dependencies: ["CSQLite"]),
        .target(name: "ArchiveLedger", dependencies: ["CSQLite"]),
        .executableTarget(name: "RelayCheck", dependencies: ["MailCore", "MailIndex", "ArchiveProbe"]),
        .testTarget(name: "MailIndexTests", dependencies: ["MailIndex", "CSQLite"]),
        .testTarget(name: "ArchiveLedgerTests", dependencies: ["ArchiveLedger", "CSQLite"]),
        .testTarget(name: "ArchiveProbeTests", dependencies: ["ArchiveProbe", "CSQLite"]),
        .testTarget(name: "MailCoreTests", dependencies: ["MailCore"])
    ]
)
