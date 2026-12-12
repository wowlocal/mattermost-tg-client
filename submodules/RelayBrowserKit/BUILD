load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The in-app browser's pure decisions (docs/relay-browser-v2.md, D7): agent strings in Russian and English, the
# language rule, the step phrases (a copy of the Hermes plugin's progress.py browser templates, kept equal by
# Tests/RelayBrowserKitTests/Resources/phrase_vectors.json) and the start page model. Foundation only: its SwiftPM
# suite runs on macOS (Package.swift).
swift_library(
    name = "RelayBrowserKit",
    module_name = "RelayBrowserKit",
    srcs = glob(["Sources/RelayBrowserKit/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    visibility = ["//visibility:public"],
)
