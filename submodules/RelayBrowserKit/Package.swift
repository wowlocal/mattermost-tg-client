// swift-tools-version:5.9
import PackageDescription

// RelayBrowserKit (docs/relay-browser-v2.md, D7): the in-app browser's pure decisions, Foundation only, so the suite runs
// on a Mac without an iOS SDK (`swift test`, or tools/relay-browser-kit-test.sh on the Mojo offload host). Relay builds
// the same directory with Bazel (BUILD, //submodules/RelayBrowserKit:RelayBrowserKit). Swift 5 mode, warnings are errors
// in both.
let package = Package(
    name: "RelayBrowserKit",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
    ],
    products: [
        .library(name: "RelayBrowserKit", targets: ["RelayBrowserKit"]),
    ],
    targets: [
        .target(
            name: "RelayBrowserKit",
            path: "Sources/RelayBrowserKit",
            swiftSettings: [
                .unsafeFlags(["-warnings-as-errors"]),
            ]
        ),
        .testTarget(
            name: "RelayBrowserKitTests",
            dependencies: ["RelayBrowserKit"],
            path: "Tests/RelayBrowserKitTests",
            resources: [
                .copy("Resources/phrase_vectors.json"),
                .copy("Resources/settings_catalog.json"),
                .copy("Resources/activity_vectors.json"),
                .copy("Resources/activity_push_vectors.json"),
            ]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
