// swift-tools-version:5.9
import PackageDescription

// RelayHomeWidgetKit (docs/relay-home-widgets.md): the catalog the app writes and the widget extension reads, Foundation
// only, so the suite runs on a Mac (`swift test`, or on the Mojo offload host). Relay builds the same directory with
// Bazel (BUILD). Swift 5 mode, warnings are errors in both.
let package = Package(
    name: "RelayHomeWidgetKit",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
    ],
    products: [
        .library(name: "RelayHomeWidgetKit", targets: ["RelayHomeWidgetKit"]),
    ],
    targets: [
        .target(
            name: "RelayHomeWidgetKit",
            path: "Sources/RelayHomeWidgetKit",
            swiftSettings: [
                .unsafeFlags(["-warnings-as-errors"]),
            ]
        ),
        .testTarget(
            name: "RelayHomeWidgetKitTests",
            dependencies: ["RelayHomeWidgetKit"],
            path: "Tests/RelayHomeWidgetKitTests",
            resources: [
                // A byte-identical copy of infra/relay-browser/hub/home-vectors.json (the server's and Android's too).
                .copy("Resources/home-vectors.json"),
            ]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
