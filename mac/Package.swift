// swift-tools-version: 6.0
import PackageDescription

// Tests use Swift Testing. Run them with scripts/test.sh: without full Xcode,
// plain `swift test` cannot find the Testing framework and runs nothing.

let package = Package(
    name: "Extend",
    platforms: [.macOS(.v14)],
    targets: [
        // Declarations for Apple's private CGVirtualDisplay classes (CoreGraphics).
        .target(
            name: "CVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        // Pure logic: wire protocol, Annex-B, touch mapping, adb, sockets. No UI frameworks.
        .target(name: "ExtendCore"),
        // System integration: virtual display, capture, encode, input injection, sessions.
        .target(name: "ExtendKit", dependencies: ["ExtendCore", "CVirtualDisplay"]),
        // Menu bar app.
        .executableTarget(name: "Extend", dependencies: ["ExtendKit"]),
        // Diagnostics and gate probes.
        .executableTarget(name: "extendctl", dependencies: ["ExtendKit"]),
        .testTarget(name: "ExtendCoreTests", dependencies: ["ExtendCore"]),
    ],
    swiftLanguageModes: [.v5]
)
