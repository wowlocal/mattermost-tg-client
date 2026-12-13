import SwiftUI
import WidgetKit

// The Relay Live Activity extension (docs/relay-live-activity.md): the agent in the Dynamic Island and on the lock
// screen. Only an ActivityConfiguration, no home-screen widgets.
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
        RelayLiveActivitySpikeWidget()
    }
}

// Spike: an empty static widget so the bundle has a body (replaced by the ActivityConfiguration).
struct RelayLiveActivitySpikeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RelayLiveActivitySpike", provider: SpikeProvider()) { _ in
            Text("Relay")
        }
        .supportedFamilies([])
    }
}

private struct SpikeEntry: TimelineEntry {
    let date: Date
}

private struct SpikeProvider: TimelineProvider {
    func placeholder(in context: Context) -> SpikeEntry { SpikeEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (SpikeEntry) -> Void) { completion(SpikeEntry(date: Date())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SpikeEntry>) -> Void) {
        completion(Timeline(entries: [SpikeEntry(date: Date())], policy: .never))
    }
}
