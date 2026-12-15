// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "notifd",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "notifd",
            path: "Sources/notifd",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
