// swift-tools-version: 6.0

import PackageDescription

// OpenClickyCore holds OpenClicky's non-UI agent logic: child-process I/O, executable
// discovery, the Claude Code and Codex harnesses, the wire-protocol parsers, the
// spoken-sentence chunker, the speech playback queue and voice choice, audio device choice, the
// listening language and custom words, and the push-to-talk shortcut model, which other apps are using the microphone, and the skills library with its bundled skills. The app target depends on it; `swift test` runs its tests
// without launching the app.
let package = Package(
    name: "OpenClickyCore",
    platforms: [
        // Matches the app's deployment target (ScreenCaptureKit needs macOS 14.2).
        .macOS("14.2")
    ],
    products: [
        .library(name: "OpenClickyCore", targets: ["OpenClickyCore"]),
        // What OpenClicky and its updater app say to each other; the updater
        // links only this.
        .library(name: "OpenClickyUpdaterMessages", targets: ["OpenClickyUpdaterMessages"]),
    ],
    targets: [
        .target(
            name: "OpenClickyCore",
            // The bundled skills and their licence notices, copied as they are (folder
            // structure kept) into the package's resource bundle, which the app embeds.
            resources: [.copy("Resources/BundledSkills")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "OpenClickyUpdaterMessages",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "OpenClickyUpdaterMessagesTests",
            dependencies: ["OpenClickyUpdaterMessages"],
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
