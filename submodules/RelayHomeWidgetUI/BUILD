load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Home Screen widgets (docs/relay-home-widgets.md): the SwiftUI views of every template, family and state, shared by
# the WidgetKit extension (Telegram:RelayLiveActivityLib) and the app's «На экран «Домой»» sheet (its previews), so
# the preview is the widget. Buttons are injected (`RelayHomeButtons`): the extension passes App Intent buttons, the
# app inert ones.
swift_library(
    name = "RelayHomeWidgetUI",
    module_name = "RelayHomeWidgetUI",
    srcs = glob(["Sources/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/RelayHomeWidgetKit:RelayHomeWidgetKit",
    ],
    visibility = ["//visibility:public"],
)
