load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Bot apps (docs/relay-agent-browser.md, "Bot apps"): web apps a bot writes for the person, kept by the
# org.relaychat.browser plugin, cached on the device and served from relayapp://<app id>/ (one origin and one storage
# per app, in a per-account website data store). The Apps tab, the app screen, the cache and its sync, and the
# relayapp scheme handler. The agent glue (load reports, the browser tools on an app) is in TelegramUI's
# RelayAgentBrowserCoordinator.
swift_library(
    name = "RelayApps",
    module_name = "RelayApps",
    srcs = glob(["Sources/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/SSignalKit/SwiftSignalKit:SwiftSignalKit",
        "//submodules/AsyncDisplayKit:AsyncDisplayKit",
        "//submodules/Display:Display",
        "//submodules/TelegramCore:TelegramCore",
        "//submodules/TelegramPresentationData:TelegramPresentationData",
        "//submodules/AccountContext:AccountContext",
        "//submodules/PresentationDataUtils:PresentationDataUtils",
        "//submodules/MattermostSync:MattermostSync",
        "//submodules/MattermostUI:MattermostUI",
        "//submodules/RelayAgentBrowser:RelayAgentBrowser",
        "//submodules/BrowserUI:BrowserUI",
        "//submodules/ComponentFlow:ComponentFlow",
        "//submodules/UIKitRuntimeUtils:UIKitRuntimeUtils",
        "//submodules/TelegramUI/Components/GlassBackgroundComponent:GlassBackgroundComponent",
    ],
    visibility = ["//visibility:public"],
)
