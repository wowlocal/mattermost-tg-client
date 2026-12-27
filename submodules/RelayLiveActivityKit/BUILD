load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The Live Activity's types shared by the app and the extension (docs/relay-live-activity.md): the ActivityAttributes
# and its ContentState (RelayBrowserKit's RelayActivityContent, Foundation only and tested there). Foundation and
# ActivityKit only, everything `@available(iOS 16.2, *)`: the app's minimum is 15.0, the extension's 16.2.
swift_library(
    name = "RelayLiveActivityKit",
    module_name = "RelayLiveActivityKit",
    srcs = glob(["Sources/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/RelayBrowserKit:RelayBrowserKit",
    ],
    visibility = ["//visibility:public"],
)
