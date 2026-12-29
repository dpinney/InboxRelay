// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "InboxRelay",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MailCore", targets: ["MailCore"]),
        .library(name: "MailIndex", targets: ["MailIndex"]),
        .library(name: "ArchiveLedger", targets: ["ArchiveLedger"]),
        .library(name: "ArchiveKit", targets: ["ArchiveEngine", "ArchiveFastmail", "RelaySources"]),
        .executable(name: "relay-check", targets: ["RelayCheck"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .systemLibrary(name: "COpenSSL", providers: [.apt(["libssl-dev"])]),
        .target(name: "ArchiveEngine", dependencies: [
            "ArchiveLedger", .target(name: "COpenSSL", condition: .when(platforms: [.linux]))
        ]),
        .target(name: "ArchiveFastmail", dependencies: ["ArchiveEngine", "ArchiveLedger", "MailCore"]),
        .target(name: "RelaySources", dependencies: ["ArchiveEngine", "ArchiveProbe", "CSQLite"]),
        .target(name: "MailCore"),
        .target(name: "ArchiveProbe", dependencies: ["CSQLite"]),
        .target(name: "MailIndex", dependencies: ["CSQLite"]),
        .target(name: "ArchiveLedger", dependencies: ["CSQLite"]),
        .executableTarget(name: "RelayCheck", dependencies: ["MailCore", "MailIndex", "ArchiveProbe"]),
        .testTarget(name: "ArchiveEngineTests", dependencies: ["ArchiveEngine", "ArchiveLedger", "RelaySources", "CSQLite", "ArchiveFastmail"]),
        .testTarget(name: "ArchiveFastmailTests", dependencies: ["ArchiveFastmail", "ArchiveLedger", "ArchiveEngine"]),
        .testTarget(name: "RelaySourcesTests", dependencies: ["RelaySources", "ArchiveEngine", "ArchiveProbe", "CSQLite"]),
        .testTarget(name: "MailIndexTests", dependencies: ["MailIndex", "CSQLite"]),
        .testTarget(name: "ArchiveLedgerTests", dependencies: ["ArchiveLedger", "CSQLite"]),
        .testTarget(name: "ArchiveProbeTests", dependencies: ["ArchiveProbe", "CSQLite"]),
        .testTarget(name: "MailCoreTests", dependencies: ["MailCore"])
    ]
)
