// swift-tools-version:5.9
import PackageDescription

// RelayCloudHandoff (docs/relay-cloud-handoff.md, "The device › iOS"; the wire: docs/relay-cloud-wire.md): the
// phone's half of the cloud browser hand-off. Relay builds the same directory with Bazel (BUILD,
// //submodules/RelayCloudHandoff:RelayCloudHandoff): one source tree, two builds, the same module name. Keep them in
// step: Swift 5 mode, iOS 15, warnings are errors in both.
//
// Telegram-free and dependency-free: Foundation, CryptoKit and WebKit (WebKit only in CloudTransfer.swift and
// CloudWebPage.swift, which compile on macOS too; UIKit only behind `#if canImport(UIKit)`). The rules (sites, wire,
// merges, deltas, budgets, the fence, routes) are host-tested on the Mac:
//   swift test        (from this directory)
let package = Package(
    name: "RelayCloudHandoff",
    platforms: [
        // Relay's floor (Telegram/BUILD minimum_os_version).
        .iOS(.v15),
        // The host tests (`swift test` on the Mac).
        .macOS(.v12),
    ],
    products: [
        .library(name: "RelayCloudHandoff", targets: ["RelayCloudHandoff"]),
    ],
    targets: [
        .target(
            name: "RelayCloudHandoff",
            path: "Sources/RelayCloudHandoff",
            swiftSettings: [
                // As the BUILD target's copts.
                .unsafeFlags(["-warnings-as-errors"]),
            ]
        ),
        // Not in Relay's Bazel build (Tests/ is outside the BUILD glob).
        .testTarget(
            name: "RelayCloudHandoffTests",
            dependencies: ["RelayCloudHandoff"],
            path: "Tests/RelayCloudHandoffTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
