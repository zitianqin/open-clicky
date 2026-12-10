// swift-tools-version: 6.0

import PackageDescription

// OpenClickyCore holds OpenClicky's non-UI agent logic: child-process I/O, executable
// discovery, the Claude Code and Codex harnesses, the wire-protocol parsers, the
// spoken-sentence chunker, the speech playback queue and voice choice, audio device choice, the
// listening language and custom words, and the push-to-talk shortcut model, and which other apps are using the microphone. The app target depends on it; `swift test` runs its tests
// without launching the app.
let package = Package(
    name: "OpenClickyCore",
    platforms: [
        // Matches the app's deployment target (ScreenCaptureKit needs macOS 14.2).
        .macOS("14.2")
    ],
    products: [
        .library(name: "OpenClickyCore", targets: ["OpenClickyCore"])
    ],
    targets: [
        .target(
            name: "OpenClickyCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "OpenClickyCoreTests",
            dependencies: ["OpenClickyCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
