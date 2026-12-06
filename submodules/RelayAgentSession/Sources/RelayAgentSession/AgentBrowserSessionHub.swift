import Foundation
import UIKit
import RelayAgentBrowser
import RelayAppsCore

/// `hub_snapshot {slug?, theme?}` (docs/relay-nav-activity-hub.md §5.5, feature `hub_snapshot`): the bot's own Hub
/// widgets rendered offscreen at the sizes the person's panel gives them, one PNG back, as `widget_snapshot` does for
/// app widgets (docs/relay-widget-snapshot.md): claimed at once, no prompt, nothing on the person's screen changes,
/// only the bot's own widgets. Their pictures are kept for the panel's pull too.
extension AgentBrowserSession {
    /// The device renders Hub widgets: it has Telegram's widget runtime (the Lab has none).
    var runsHubSnapshots: Bool {
        return RelayNativeWidgets.make != nil
    }

    func hubSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard self.runsHubSnapshots else {
            return .failure("unsupported", "this client does not run Telegram-format widgets")
        }
        let store = RelayHubStore.store(for: self.apps)
        await store.pullNow(reason: "hub_snapshot")
        guard store.featureEnabled == true else {
            return .failure("unsupported", "the server has no hub feature for this device")
        }
        var widgets = store.widgets.filter { $0.bot == command.botUserId }
        if let slug = command.string("slug")?.lowercased(), !slug.isEmpty, slug != "all" {
            widgets = widgets.filter { $0.slug == slug }
            if widgets.isEmpty {
                return .failure("not_found", "you have no Hub widget \(slug) for this person")
            }
        }
        guard !widgets.isEmpty else {
            return .failure("no_widgets", "you have no Hub widgets for this person")
        }
        guard let darks = AgentBrowserSession.snapshotThemes(command.string("theme")) else {
            return .failure("bad_args", "theme is light, dark or both")
        }
        let width = self.screens?.windowContainerView?.bounds.width ?? UIScreen.main.bounds.width
        let metrics = RelayHubMetrics(width: min(width, 640.0))
        let tiles = store.tiles()
        let order = tiles.map(\.id)
        let now = Date()
        let timeout = min(max((command.double("wait_ms") ?? 5000.0) / 1000.0, 1.0), 10.0)
        let until = command.deadline.addingTimeInterval(-3.0)
        var left = widgets.count * darks.count
        var columns: [RelaySnapshotSheet.Column] = []
        var reports: [[String: Any]] = []
        for dark in darks {
            let theme = self.hubTheme(dark: dark)
            var cells: [RelaySnapshotSheet.Cell] = []
            for widget in widgets {
                let size = RelayHubArrangement.size(of: widget, layout: store.layout)
                let frame = metrics.tileSize(size)
                let share = min(timeout, until.timeIntervalSinceNow / Double(max(1, left)))
                left -= 1
                var shot: RelayOffscreenShot
                if share < 0.5 {
                    shot = RelayOffscreenShot(image: nil, size: frame, report: ["id": widget.id, "slug": widget.slug, "theme": dark ? "dark" : "light", "rendered": false, "reason": "no time left in the command"])
                } else {
                    shot = await store.host.offscreenSnapshot(widget, size: frame, theme: theme, timeout: share)
                }
                shot.report["size"] = size.rawValue
                shot.report["sizes"] = widget.sizes.map(\.rawValue)
                if size != widget.size {
                    shot.report["person_size"] = size.rawValue
                }
                var verdict: RelayWidgetRelevanceVerdict?
                if let hidden = RelayHubArrangement.hiddenReason(widget, relevance: store.relevance ?? RelayWidgetRelevanceProviders.provider, now: now, verdict: &verdict) {
                    shot.report["shown_in_hub"] = false
                    shot.report["hidden"] = hidden.rawValue
                } else {
                    shot.report["shown_in_hub"] = true
                    shot.report["position"] = (order.firstIndex(of: widget.id) ?? -1) + 1
                }
                if let score = verdict?.score {
                    shot.report["relevance_score"] = score
                }
                shot.report["stale"] = widget.isStale(now: now)
                reports.append(shot.report)
                cells.append(RelaySnapshotSheet.Cell(image: shot.image, size: frame, label: "\(widget.title.isEmpty ? widget.slug : widget.title) · \(size == .s ? "S" : "M")\(widget.isStale(now: now) ? " · stale" : "")", card: .glass(RelayHubMetrics.cornerRadius)))
            }
            columns.append(RelaySnapshotSheet.Column(dark: dark, cells: cells))
        }
        guard let sheet = RelaySnapshotSheet.compose(columns, maxPixels: 1800.0, maxScale: 2.0) else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        let rendered = reports.filter { ($0["rendered"] as? Bool) == true }.count
        var result = AgentBrowserResult(ok: rendered > 0, outcome: "rendered \(rendered) of \(reports.count) Hub widget pictures offscreen at the person's tile sizes (\(Int(metrics.tileSize(.s).width))×96 small, \(Int(metrics.tileSize(.m).width))×96 wide; nothing shown on the person's screen)", error: rendered > 0 ? nil : "not_rendered")
        result.imageJPEG = sheet.png
        result.imageMIME = "image/png"
        result.extra["widgets"] = reports
        result.extra["image_size"] = [Int(sheet.pixels.width), Int(sheet.pixels.height)]
        result.extra["muted"] = store.mutedBots.contains { $0.bot == command.botUserId }
        result.extra["hub_order"] = order.filter { id in widgets.contains { $0.id == id } }
        return result
    }

    private func hubTheme(dark: Bool) -> RelayAppsTheme {
        if let current = self.presentation?.appsTheme, current.isDark == dark {
            return current
        }
        return RelayAppsTheme.system(dark: dark)
    }
}
