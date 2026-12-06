load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The cloud browser hand-off, the phone's half (docs/relay-cloud-handoff.md, "The device › iOS"; the wire:
# docs/relay-cloud-wire.md): the wire's messages, the site rule, the transfer of a page's state with its merges, the
# sync socket to the cloud service (deltas, budgets, the heartbeat), the routes and remote tasks, and the fence.
# Telegram-free and dependency-free (Foundation, CryptoKit, WebKit; UIKit behind canImport). SwiftPM builds the same
# directory for the host tests (Package.swift, `swift test`); Tests/ is outside this glob. The session's hooks are in
# RelayAgentSession (AgentBrowserSessionCloud.swift).
swift_library(
    name = "RelayCloudHandoff",
    module_name = "RelayCloudHandoff",
    srcs = glob(["Sources/RelayCloudHandoff/**/*.swift"]),
    copts = [
        "-warnings-as-errors",
    ],
    visibility = ["//visibility:public"],
)
