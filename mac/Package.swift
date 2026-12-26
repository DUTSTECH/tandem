// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Tandem",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "TandemCore"),
        .executableTarget(name: "Tandem", dependencies: ["TandemCore"]),
        // Test helper only. Never copied into the app.
        .executableTarget(name: "tandem-peer", dependencies: ["TandemCore"]),
    ],
    swiftLanguageModes: [.v5]
)
