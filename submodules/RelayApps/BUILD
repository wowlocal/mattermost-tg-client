load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Bot apps (docs/relay-agent-browser.md, "Bot apps"): web apps a bot writes for the person, kept by the
# org.relaychat.browser plugin, cached on the device and served from relayapp://<app id>/ (one origin and one storage
# per app, in a per-account website data store). The agent glue (load reports, the browser tools on an app) is in
# RelayAgentSession (the session core) and its Relay adapter RelayAgentSessionRelay.
#
# Two targets, one directory each (the globs must not overlap):
# - RelayAppsCore (Sources/RelayAppsCore): Telegram-free. The cache and its sync, the relayapp scheme handler, the
#   native helpers, relay.agent, the widget host, and the views: the Apps tab's grid and tiles, the app screen with
#   its morph and capsule. The Relay Lab builds the same directory with SwiftPM (Package.swift, same module name);
#   tools/relay-lab-check.sh fails on a Telegram import here.
# - RelayApps (Sources/RelayApps): Relay's adapter. The Apps tab and app screen view controllers, MattermostSync as
#   the plugin transport, Telegram's glass and theme, the chat and the alerts, and the native widget renderer
#   (RelayTGWidgetKit: Telegram's widget runtime for widgets with a `tg_entry`).
swift_library(
    name = "RelayAppsCore",
    module_name = "RelayAppsCore",
    srcs = glob(["Sources/RelayAppsCore/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/RelayAgentBrowser:RelayAgentBrowser",
        "//submodules/RelayHomeWidgetKit:RelayHomeWidgetKit",
    ],
    visibility = ["//visibility:public"],
)

swift_library(
    name = "RelayApps",
    module_name = "RelayApps",
    srcs = glob(["Sources/RelayApps/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        ":RelayAppsCore",
        "//submodules/SSignalKit/SwiftSignalKit:SwiftSignalKit",
        "//submodules/AsyncDisplayKit:AsyncDisplayKit",
        "//submodules/Display:Display",
        "//submodules/TelegramCore:TelegramCore",
        "//submodules/TelegramPresentationData:TelegramPresentationData",
        "//submodules/AccountContext:AccountContext",
        "//submodules/PresentationDataUtils:PresentationDataUtils",
        "//submodules/TelegramUI/Components/AlertComponent",
        "//submodules/ContextUI:ContextUI",
        "//submodules/AvatarNode:AvatarNode",
        "//submodules/MattermostSync:MattermostSync",
        "//submodules/MattermostUI:MattermostUI",
        "//submodules/RelayAgentBrowser:RelayAgentBrowser",
        "//submodules/BrowserUI:BrowserUI",
        "//submodules/ComponentFlow:ComponentFlow",
        "//submodules/UIKitRuntimeUtils:UIKitRuntimeUtils",
        "//submodules/TelegramUI/Components/GlassBackgroundComponent:GlassBackgroundComponent",
        "//submodules/RelayTGWidgets:RelayTGWidgetKit",
        "//submodules/TelegramUI/Components/MessageWidget/MessageWidget",
        "//submodules/TelegramUI/Components/MessageWidget/WidgetCoreValues",
    ],
    visibility = ["//visibility:public"],
)
