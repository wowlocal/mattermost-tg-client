load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The agent session (docs/relay-agent-browser.md): a bot's browser commands from the org.relaychat.browser plugin, run
# on the person's device. Its own module, out of TelegramUI, so editing it rebuilds neither TelegramUI nor the app's
# other modules.
#
# Two targets, one directory each (the globs must not overlap):
# - RelayAgentSession (Sources/RelayAgentSession): Telegram-free. The claim, the run queue and delivery, cancel, the
#   person in control (hand-over, Take over) and the relaunch report, the store, the permission and eval-grant
#   policy, app_open / app_report, the native helpers' environment, and the views: the agent bar, the cover and the
#   code question's card and sheet (the permission question is an alert the host presents). The Relay Lab builds the
#   same directory with SwiftPM (Package.swift, same module name); tools/relay-lab-check.sh fails on a Telegram
#   import here.
# - RelayAgentSessionRelay (Sources/RelayAgentSessionRelay): Relay's adapter (RelayAgentBrowserCoordinator). The
#   navigation stack and BrowserScreen (minimize, HTTP auth), Telegram's sheet shells and presentation, the account's
#   preferences, MattermostSync as the plugin session, the browsing context and the DEBUG remote.
swift_library(
    name = "RelayAgentSession",
    module_name = "RelayAgentSession",
    srcs = glob(["Sources/RelayAgentSession/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/RelayAgentBrowser:RelayAgentBrowser",
        "//submodules/RelayBrowserKit:RelayBrowserKit",
        "//submodules/RelayApps:RelayAppsCore",
        "//submodules/RelayCloudHandoff:RelayCloudHandoff",
    ],
    visibility = ["//visibility:public"],
)

swift_library(
    name = "RelayAgentSessionRelay",
    module_name = "RelayAgentSessionRelay",
    srcs = glob(["Sources/RelayAgentSessionRelay/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        ":RelayAgentSession",
        "//submodules/SSignalKit/SwiftSignalKit:SwiftSignalKit",
        "//submodules/AsyncDisplayKit:AsyncDisplayKit",
        "//submodules/Display:Display",
        "//submodules/UIKitRuntimeUtils:UIKitRuntimeUtils",
        "//submodules/TelegramCore:TelegramCore",
        "//submodules/TelegramPresentationData:TelegramPresentationData",
        "//submodules/AccountContext:AccountContext",
        "//submodules/TelegramCallsUI:TelegramCallsUI",
        "//submodules/ChatInterfaceState:ChatInterfaceState",
        "//submodules/MattermostSync:MattermostSync",
        "//submodules/MattermostUI:MattermostUI",
        "//submodules/PresentationDataUtils:PresentationDataUtils",
        "//submodules/ComponentFlow:ComponentFlow",
        "//submodules/TelegramUI/Components/AlertComponent:AlertComponent",
        "//submodules/ItemListUI:ItemListUI",
        "//submodules/RelayAgentBrowser:RelayAgentBrowser",
        "//submodules/RelayBrowserKit:RelayBrowserKit",
        "//submodules/RelayApps:RelayAppsCore",
        "//submodules/RelayApps:RelayApps",
        "//submodules/RelayCloudHandoff:RelayCloudHandoff",
        "//submodules/BrowserUI:BrowserUI",
        "//submodules/MattermostSyncCore:MattermostSyncCore",
        "//submodules/TelegramUI/Components/MessageWidget/WidgetCoreValues",
        "//submodules/TelegramUI/Components/MessageWidget/MessageWidget",
        "//submodules/RelayTGWidgets:RelayTGWidgetKit",
        "//submodules/TelegramUI/Components/Chat/ChatMessageWidgetBubbleContentNode",
        "//submodules/TelegramAudio:TelegramAudio",
        "//submodules/RelayLiveActivityKit:RelayLiveActivityKit",
        "//submodules/MattermostPush:MattermostPush",
    ],
    visibility = ["//visibility:public"],
)
