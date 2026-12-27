load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Home Screen widgets (docs/relay-home-widgets.md): what the app and the WidgetKit extension share through the App
# Group: the catalog of sources (cards and Apps widgets), its file store, the keys, the stamp and the pure template
# models. Foundation only, so its SwiftPM suite runs on a Mac (Package.swift); the SwiftUI views live in the extension
# library and in the app's preview, not here.
swift_library(
    name = "RelayHomeWidgetKit",
    module_name = "RelayHomeWidgetKit",
    srcs = glob(["Sources/RelayHomeWidgetKit/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    visibility = ["//visibility:public"],
)
