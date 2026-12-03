import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues

/// Runs a widget off screen and reports how it ran (docs/relay-telegram-widgets.md, §3.7): the bot's feedback after it
/// posts a widget (`widget_report`), and the DEBUG corpus boot. Main thread.
public enum RelayTGWidgetProbe {
    /// Boots `source` at `width` with `state`, lets it run `settle` seconds, and answers its height, whether it started,
    /// its stop reason, its last error and the runtime's diagnostics (refused CSS, blocked calls, limits).
    /// `sentinelKey` (the widget's, e.g. `post:<id>`): a widget the sentinel turned off is not booted, and this boot is
    /// recorded like a bubble's, so a widget that crashes Relay in a probe is turned off too.
    @MainActor
    public static func run(source: String, state: MessageWidgetState = .empty, context: MessageWidgetContext = MessageWidgetContext(), palette: RelayTGWidgetPalette? = nil, width: CGFloat = 360.0, settle: TimeInterval = 0.4, sentinelKey: String? = nil) async -> [String: Any] {
        RelayTGWidgets.bootstrap()
        if let sentinelKey, RelayTGWidgetSentinel.shared.isDisabled(key: sentinelKey) {
            return ["running": false, "disabled": true, "error": "turned off on this device after it crashed Relay"]
        }
        let started = CACurrentMediaTime()
        let theme = palette?.theme ?? MessageWidgetTheme.light
        if let sentinelKey {
            RelayTGWidgetSentinel.shared.willBoot(key: sentinelKey)
        }
        guard let instance = MessageWidgetInstance(source: source, theme: theme, stoppedLabel: RelayTGWidgets.stoppedLabel, maxMessageLength: RelayTGWidgets.maxMessageLength, locale: RelayTGWidgets.locale, context: context, state: state) else {
            if let sentinelKey {
                RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
            }
            return ["running": false, "error": "the runtime made no widget"]
        }
        _ = instance.layoutPainted(width: width, timeout: 1.0)
        if let sentinelKey {
            RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
        }
        try? await Task.sleep(nanoseconds: UInt64(max(0.05, settle) * 1_000_000_000))
        _ = instance.layout(width: width)
        var report: [String: Any] = [
            "width": Double(width),
            "boot_ms": Int((CACurrentMediaTime() - started) * 1000.0),
            "failed_to_start": instance.failedToStart,
            "running": !instance.failedToStart && instance.deadReason == nil,
        ]
        report["height"] = instance.reportedHeight.map { Double($0) } ?? NSNull()
        if let reason = instance.deadReason {
            report["stopped"] = reason
        }
        if let error = instance.lastError {
            report["error"] = error
        }
        let diagnostics = instance.diagnostics.suffix(30).map { "\($0.kind): \($0.detail)" }
        if !diagnostics.isEmpty {
            report["diagnostics"] = diagnostics
        }
        instance.destroy()
        return report
    }
}
