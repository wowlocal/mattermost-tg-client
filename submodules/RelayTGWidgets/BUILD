load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Relay's host layer over Telegram's native widget runtime (docs/relay-telegram-widgets.md, §2): Telegram-free, shared
# by the chat's widget bubble and the Apps tab's `renderer: telegram` tiles.
swift_library(
    name = "RelayTGWidgetKit",
    module_name = "RelayTGWidgetKit",
    srcs = glob([
        "Sources/RelayTGWidgetKit/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/TelegramUI/Components/MessageWidget/MessageWidget",
        "//submodules/TelegramUI/Components/MessageWidget/WidgetCoreValues",
        "//submodules/MattermostSyncCore:MattermostSyncCore",
    ],
    visibility = [
        "//visibility:public",
    ],
)
