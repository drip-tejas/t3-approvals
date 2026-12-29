// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "T3Approvals",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ApprovalsCore", swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals")], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "T3Approvals", dependencies: ["ApprovalsCore"]),
        .testTarget(name: "ApprovalsCoreTests", dependencies: ["ApprovalsCore"]),
    ]
)
