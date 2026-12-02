// swift-tools-version:5.9
import PackageDescription

// Hinds TV for macOS. HindsCore is Foundation-only (portal client, playlist parsing, the TS→HLS
// segmenter) and unit-tested; HindsTV is the SwiftUI app on top of it. No third-party packages:
// playback is Apple's own AVPlayer.
let package = Package(
    name: "HindsMac",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "HindsCore"),
        .executableTarget(name: "HindsTV", dependencies: ["HindsCore"]),
        .testTarget(name: "HindsCoreTests", dependencies: ["HindsCore"]),
    ]
)
