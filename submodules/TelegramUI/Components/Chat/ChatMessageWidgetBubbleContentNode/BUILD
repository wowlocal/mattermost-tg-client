load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# A Telegram-format widget in a Mattermost post, drawn by Telegram's native runtime (docs/relay-telegram-widgets.md,
# §3.3). Upstream's node of the same name is the reference; this one is Relay's.
swift_library(
    name = "ChatMessageWidgetBubbleContentNode",
    module_name = "ChatMessageWidgetBubbleContentNode",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/Display",
        "//submodules/LottieSettings:LottieSettings",
        "//submodules/AsyncDisplayKit",
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/TelegramCore",
        "//submodules/TelegramPresentationData",
        "//submodules/AccountContext",
        "//submodules/UndoUI",
        "//submodules/MattermostSync",
        "//submodules/MattermostSyncCore",
        "//submodules/TelegramUI/Components/ChatControllerInteraction",
        "//submodules/TelegramUI/Components/Chat/ChatMessageBubbleContentNode",
        "//submodules/TelegramUI/Components/Chat/ChatMessageItemCommon",
        "//submodules/TelegramUI/Components/MessageWidget/MessageWidget",
        "//submodules/TelegramUI/Components/MessageWidget/WidgetCoreValues",
        "//submodules/RelayTGWidgets:RelayTGWidgetKit",
        "//submodules/RelayApps:RelayAppsCore",
        "//submodules/TelegramUI/Components/Chat/ChatSwipeToReplyRecognizer",
    ],
    visibility = [
        "//visibility:public",
    ],
)
