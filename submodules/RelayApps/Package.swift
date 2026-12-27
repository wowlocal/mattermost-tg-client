// swift-tools-version:5.9
import PackageDescription

// RelayAppsCore for the Relay Lab (RelayLab/project.yml). Relay builds the same directory with Bazel
// (BUILD, //submodules/RelayApps:RelayAppsCore): one source tree, two builds, the same module name. Keep them in step:
// Swift 5 mode, iOS 15, warnings are errors in both. Sources/RelayApps (Relay's Telegram adapter) is Bazel-only and
// not a target here. tools/relay-lab-check.sh builds both and fails on a Telegram import in Sources/RelayAppsCore.
let package = Package(
    name: "RelayApps",
    platforms: [
        // Relay's floor (Telegram/BUILD minimum_os_version).
        .iOS(.v15),
    ],
    products: [
        .library(name: "RelayAppsCore", targets: ["RelayAppsCore"]),
    ],
    dependencies: [
        .package(path: "../RelayAgentBrowser"),
        .package(path: "../RelayHomeWidgetKit"),
    ],
    targets: [
        .target(
            name: "RelayAppsCore",
            dependencies: [
                .product(name: "RelayAgentBrowser", package: "RelayAgentBrowser"),
                .product(name: "RelayHomeWidgetKit", package: "RelayHomeWidgetKit"),
            ],
            path: "Sources/RelayAppsCore",
            swiftSettings: [
                // As the BUILD target's copts. Allowed: the Lab uses this package by path.
                .unsafeFlags(["-warnings-as-errors"]),
            ]
        ),
        // Unit tests of the core's pure parts (the manifest, the tab's layout), run on an iOS simulator or Mac Catalyst:
        //   xcodebuild test -scheme RelayApps -destination 'platform=macOS,variant=Mac Catalyst' (from this directory)
        // Not in Relay's Bazel build (Tests/ is outside the BUILD globs).
        .testTarget(
            name: "RelayAppsCoreTests",
            dependencies: ["RelayAppsCore"],
            path: "Tests/RelayAppsCoreTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
