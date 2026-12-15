// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "notif",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "notif",
            path: "Sources/notif",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
