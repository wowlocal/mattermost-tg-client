// swift-tools-version:5.9
// MATTERMOST: host tests of TelegramCore's pure Mattermost helpers (the files are linked in, not copied).
// Run: `swift test` here.
import PackageDescription

let package = Package(
    name: "TelegramCoreMattermostTests",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "NewTopicSlots", path: "Sources/NewTopicSlots"),
        .testTarget(name: "NewTopicSlotsTests", dependencies: ["NewTopicSlots"], path: "Tests/NewTopicSlotsTests"),
    ]
)
