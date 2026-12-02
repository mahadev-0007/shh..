// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SshmApp",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0"),
    ],
    targets: [
        // The chat mode's brain: stream-json parsing, the transcript model, the
        // engine and the chat store. Foundation only, no AppKit, so an iOS
        // build can share it and the Rust and TypeScript ports have one
        // reference to follow.
        .target(name: "ChatCore", path: "Sources/ChatCore"),
        .executableTarget(
            name: "SshmApp",
            dependencies: ["SwiftTerm", "Sparkle", "ChatCore"],
            path: "Sources/SshmApp"
        ),
        // Drives the chat engine from a terminal, against a local shell or a
        // real server. For development; not shipped in the app bundle.
        .executableTarget(name: "chatprobe", dependencies: ["ChatCore"],
                          path: "Sources/chatprobe"),
        .testTarget(name: "ChatCoreTests", dependencies: ["ChatCore"],
                    path: "Tests/ChatCoreTests",
                    resources: [.copy("Fixtures")]),
    ]
)
