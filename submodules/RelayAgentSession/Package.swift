// swift-tools-version:5.9
import PackageDescription

// RelayAgentSession for the Relay Lab (RelayLab/project.yml). Relay builds the same directory with Bazel
// (BUILD, //submodules/RelayAgentSession:RelayAgentSession): one source tree, two builds, the same module name. Keep them
// in step: Swift 5 mode, iOS 15, warnings are errors in both. Sources/RelayAgentSessionRelay (Relay's Telegram adapter)
// is Bazel-only and not a target here. tools/relay-lab-check.sh builds both and fails on a Telegram import in
// Sources/RelayAgentSession.
let package = Package(
    name: "RelayAgentSession",
    platforms: [
        // Relay's floor (Telegram/BUILD minimum_os_version).
        .iOS(.v15),
    ],
    products: [
        .library(name: "RelayAgentSession", targets: ["RelayAgentSession"]),
    ],
    dependencies: [
        .package(path: "../RelayAgentBrowser"),
        .package(path: "../RelayApps"),
        .package(path: "../RelayCloudHandoff"),
        .package(path: "../RelayBrowserKit"),
    ],
    targets: [
        .target(
            name: "RelayAgentSession",
            dependencies: [
                .product(name: "RelayAgentBrowser", package: "RelayAgentBrowser"),
                .product(name: "RelayAppsCore", package: "RelayApps"),
                .product(name: "RelayCloudHandoff", package: "RelayCloudHandoff"),
                .product(name: "RelayBrowserKit", package: "RelayBrowserKit"),
            ],
            path: "Sources/RelayAgentSession",
            swiftSettings: [
                // As the BUILD target's copts. Allowed: the Lab uses this package by path.
                .unsafeFlags(["-warnings-as-errors"]),
            ]
        ),
        // Unit tests of the core's pure decisions, run on an iOS simulator:
        //   xcodebuild test -scheme RelayAgentSession -destination 'id=<simulator>' (from this directory)
        // Not in Relay's Bazel build (Tests/ is outside the BUILD globs).
        .testTarget(
            name: "RelayAgentSessionTests",
            dependencies: ["RelayAgentSession", .product(name: "RelayBrowserKit", package: "RelayBrowserKit")],
            path: "Tests/RelayAgentSessionTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
