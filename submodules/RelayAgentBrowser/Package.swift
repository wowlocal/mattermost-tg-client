// swift-tools-version:5.9
import PackageDescription

// RelayAgentBrowser for the Relay Lab (RelayLab/project.yml). Relay itself builds the same directory with Bazel
// (BUILD, //submodules/RelayAgentBrowser:RelayAgentBrowser): one source tree, two builds, the same module name.
// Keep the two in step: the BUILD target has no copts, so neither has this one. tools/relay-lab-check.sh builds both.
let package = Package(
    name: "RelayAgentBrowser",
    platforms: [
        // Relay's floor (Telegram/BUILD minimum_os_version).
        .iOS(.v15),
    ],
    products: [
        .library(name: "RelayAgentBrowser", targets: ["RelayAgentBrowser"]),
    ],
    targets: [
        // Foundation + WebKit (UIKit for the screenshot). No dependencies and no resources: Bazel compiles the same
        // files inside the Telegram build.
        .target(
            name: "RelayAgentBrowser",
            path: "Sources/RelayAgentBrowser",
            exclude: ["Vendor/LICENSE-page-agent", "Vendor/LICENSE-Gepetto"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
