// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Ferry",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Ferry", targets: ["Ferry"]),
        .library(name: "FerryCore", targets: ["FerryCore"]),
    ],
    targets: [
        // UI-independent core: wire protocol, sanitizer, discovery, transfer client/server.
        .target(name: "FerryCore"),
        // The app (SwiftUI GUI + headless test modes in the same binary).
        .executableTarget(name: "Ferry", dependencies: ["FerryCore"]),
        // Build-time helper that renders the app icon PNGs.
        .executableTarget(name: "IconGen"),
        // Build-time helper that renders the DMG window background.
        .executableTarget(name: "DMGArt"),
        // Unit tests (Swift Testing; works with the Command Line Tools): `swift test`.
        .testTarget(name: "FerryCoreTests", dependencies: ["FerryCore"]),
    ],
    swiftLanguageVersions: [.v5]
)
