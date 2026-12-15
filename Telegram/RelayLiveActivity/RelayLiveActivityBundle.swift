import SwiftUI
import WidgetKit
import RelayLiveActivityKit

// The Relay Live Activity extension (docs/relay-live-activity.md): the agent in the Dynamic Island and on the lock
// screen, and the Home Screen widgets bots build (docs/relay-home-widgets.md).
//
// The rules_apple fork links every ios_extension with `-e _NSExtensionMain` (no `provides_main`), so the SwiftUI
// `@main` on the WidgetBundle cannot be the entry point by itself: this hand-written wrapper is, as in
// Telegram/WidgetKitWidget/TodayViewController.swift (`AllWidgetsEntryPoint`).
@main
struct RelayLiveActivityEntryPoint {
    static func main() {
        RelayLiveActivityBundle.main()
    }
}

struct RelayLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        RelayAgentActivityWidget()
        // Home Screen widgets that bots build (docs/relay-home-widgets.md): App Intent configuration, iOS 17.
        if #available(iOS 17.0, *) {
            RelayHomeWidget()
        }
        if #available(iOS 17.0, *) {
            RelayHomeLockWidget()
        }
    }
}
