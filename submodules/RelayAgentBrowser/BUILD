load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# Relay Agent Browser (docs/relay-agent-browser.md): drives the in-app browser's WKWebView for a bot through the
# org.relaychat.browser plugin. Foundation + WebKit only (UIKit for the screenshot); the app glue is in TelegramUI.
# Vendor/ is Gepetto's page observation (MIT, LICENSE-Gepetto).
swift_library(
    name = "RelayAgentBrowser",
    module_name = "RelayAgentBrowser",
    srcs = glob(["Sources/RelayAgentBrowser/**/*.swift"]),
    visibility = ["//visibility:public"],
)
