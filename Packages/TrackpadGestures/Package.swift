// swift-tools-version:5.9
import PackageDescription

// Title-bar, Dock and menu-bar trackpad gestures for window management.
// Ported from Swoosh (MIT, see LICENSE-swoosh) and adapted for Loop.
let package = Package(
    name: "TrackpadGestures",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TrackpadGestures", targets: ["TrackpadGestures"]),
    ],
    targets: [
        // Pure logic: layouts, swipe grammar, geometry, hit-test policy. No AppKit.
        .target(name: "TrackpadGesturesCore", path: "Sources/TrackpadGesturesCore"),
        .target(
            name: "TrackpadGestures",
            dependencies: ["TrackpadGesturesCore"],
            path: "Sources/TrackpadGestures",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        .testTarget(name: "TrackpadGesturesCoreTests", dependencies: ["TrackpadGesturesCore"],
                    path: "Tests/TrackpadGesturesCoreTests"),
    ]
)
