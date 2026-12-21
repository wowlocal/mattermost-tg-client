import Foundation
import UIKit
import RelayAgentBrowser
import RelayAppsCore

/// Offscreen snapshots (docs/relay-widget-snapshot.md): a bot looks at what it made without anything showing on the
/// person's phone. `widget_snapshot {app, widget?, size?, theme?, version?}`, `app_snapshot {app, path?, theme?, full?,
/// version?}` and `chat_widget_snapshot {post_id, theme?, width?}` are claimed at once (no task page, no queue), need
/// no permission (only the app's own bot, or the post's author) and render fresh pages in the widget host's holder,
/// never the person's tiles or app screens. Each answers one PNG and the render's report.
extension AgentBrowserSession {
    static let snapshotActions: Set<String> = ["widget_snapshot", "chat_widget_snapshot", "app_snapshot", "hub_snapshot", "relevance_explain", "relevance_snapshot", "app_browse_debug", "app_log", "location"]

    /// What this device runs, for its claims' `features`: the server refuses it a snapshot it does not list.
    var snapshotFeatures: [String] {
        // app_browse_debug, app_log: a bot debugging its app's data refresh (docs/relay-agent-browser.md, "Debugging an
        // app's data refresh"); snapshot_browse: app_snapshot / widget_snapshot take `browse: true`.
        // location: `client_location` (docs/relay-location-widgets.md), the phone's fix once, after the OS prompt.
        var features = ["widget_snapshot", "app_snapshot", "app_browse_debug", "app_log", "snapshot_browse", "location"]
        if self.screens?.runsChatWidgetSnapshots ?? false {
            features.append("chat_widget_snapshot")
        }
        if self.runsHubSnapshots {
            features.append("hub_snapshot")
        }
        // Widget relevance (SPEC.md §8): explain, a surface as at another instant, widget faces.
        features.append(contentsOf: AgentBrowserSession.relevanceFeatures)
        return features
    }

    /// light / dark / both (the default, light first) → the themes to render.
    static func snapshotThemes(_ value: String?) -> [Bool]? {
        switch (value ?? "both").lowercased() {
        case "light":
            return [false]
        case "dark":
            return [true]
        case "both", "":
            return [false, true]
        default:
            return nil
        }
    }

    func runSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let started = Date()
        var result: AgentBrowserResult
        switch command.action {
        case "chat_widget_snapshot":
            result = await self.screens?.chatWidgetSnapshot(command) ?? .failure("unavailable", "no screens")
        case "widget_snapshot", "app_snapshot":
            result = await self.appSnapshot(command)
        case "hub_snapshot":
            result = await self.hubSnapshot(command)
        case "relevance_explain", "relevance_snapshot":
            return await self.runRelevanceCommand(command)
        case "app_browse_debug", "app_log":
            result = await self.appDebugCommand(command)
        case "location":
            return await AgentBrowserSession.locationCommand(command)
        default:
            result = .failure("unknown_action", "unknown snapshot \(command.action)")
        }
        result.extra["rendered_on"] = "phone"
        result.extra["device"] = AgentBrowserSession.snapshotDevice(width: self.screens?.windowContainerView?.bounds.width, dark: self.presentation?.appsTheme?.isDark)
        result.extra["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        self.debugEvents.append("snapshot \(command.action) \(command.id.prefix(8)): \(result.ok ? "ok" : (result.error ?? "failed")) \(result.extra["total_ms"] ?? 0) ms")
        return result
    }

    static func snapshotDevice(width: CGFloat?, dark: Bool?) -> [String: Any] {
        var device: [String: Any] = ["model": UIDevice.current.model, "system": "iOS \(UIDevice.current.systemVersion)", "width": Int(width ?? UIScreen.main.bounds.width), "scale": UIScreen.main.scale]
        if let dark {
            device["theme"] = dark ? "dark" : "light"
        }
        return device
    }

    private func appSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let appId = command.string("app")?.lowercased(), !appId.isEmpty else {
            return .failure("bad_args", "\(command.action) needs app (the app id)")
        }
        let manager = self.apps
        if manager.app(appId) == nil {
            await manager.pullNow(reason: "\(command.action) \(appId)")
        }
        guard let app = manager.app(appId) else {
            return .failure("app_not_found", "the device has no app \(appId) (deleted, or not this person's)")
        }
        guard app.botUserId == command.botUserId else {
            return .failure("not_your_app", "\(appId) was made by another bot")
        }
        let before = manager.headSnapshot(appId)?.version
        if let version = command.string("version"), !version.isEmpty {
            await manager.ensureVersion(appId, version)
        }
        let requested = command.string("version") ?? ""
        let cached = manager.headSnapshot(appId)?.version ?? ""
        guard !cached.isEmpty else {
            return .failure("version_not_cached", "the device has no version of \(appId) yet")
        }
        guard let darks = AgentBrowserSession.snapshotThemes(command.string("theme")) else {
            return .failure("bad_args", "theme is light, dark or both")
        }
        // The device just changed the app's version: capture twice (RelaySnapshotSheet.captures).
        let switched = before != cached
        var result: AgentBrowserResult
        if command.action == "app_snapshot" {
            result = await self.pageSnapshot(command, appId: appId, darks: darks, versionSwitched: switched)
        } else {
            result = await self.widgetsSnapshot(command, appId: appId, darks: darks, versionSwitched: switched)
        }
        result.extra["app"] = appId
        result.extra["version"] = cached
        if !requested.isEmpty, requested != cached {
            result.extra["version_note"] = "asked for \(requested), the device has \(cached)"
        }
        return result
    }

    private func appsTheme(dark: Bool) -> RelayAppsTheme {
        if let current = self.presentation?.appsTheme, current.isDark == dark {
            return current
        }
        return RelayAppsTheme.system(dark: dark)
    }

    private func widgetsSnapshot(_ command: AgentBrowserCommand, appId: String, darks: [Bool], versionSwitched: Bool) async -> AgentBrowserResult {
        let manager = self.apps
        guard var specs = manager.headSnapshot(appId)?.manifest.widgets, !specs.isEmpty else {
            return .failure("no_widgets", "\(appId) declares no widgets (relay.json \"widgets\")")
        }
        if let wanted = command.string("widget")?.lowercased(), !wanted.isEmpty {
            specs = specs.filter { $0.id.lowercased() == wanted }
            if specs.isEmpty {
                return .failure("bad_args", "\(appId) has no widget \(wanted)")
            }
        }
        var size: RelayWidgetSize?
        if let raw = command.string("size"), !raw.isEmpty {
            guard let parsed = RelayWidgetSize(rawValue: raw.lowercased()) else {
                return .failure("bad_args", "size is s, m or l")
            }
            size = parsed
        }
        // `face` (SPEC.md §8): one widget drawn in one of its faces, with its priority, size and reason now.
        var faceName: String?
        if let face = command.string("face"), !face.isEmpty {
            guard specs.count == 1, let spec = specs.first else {
                return .failure("bad_args", "face needs widget (one widget)")
            }
            let relevance = RelayAppsRelevance.relevance(for: manager)
            guard let verdict = relevance.engine.faceVerdict(.widget(app: appId, widget: spec.id), face: face) else {
                return .failure("bad_args", "\(appId)/\(spec.id) has no face \(face) (a rule id or a rule's face, or otherwise)")
            }
            relevance.snapshotFaces["\(appId)/\(spec.id)"] = RelayAppsRelevance.faceJSON(verdict, by: "face")
            faceName = face
        }
        defer {
            if faceName != nil, let spec = specs.first {
                RelayAppsRelevance.relevance(for: manager).snapshotFaces["\(appId)/\(spec.id)"] = nil
            }
        }
        let placed = self.placedWidgets(appId)
        let metrics = self.widgetMetrics()
        let timeout = min(max((command.double("wait_ms") ?? 5000.0) / 1000.0, 1.0), 10.0)
        var columns: [RelaySnapshotSheet.Column] = []
        var reports: [[String: Any]] = []
        if let size {
            for spec in specs where !spec.sizes.contains(size) {
                return .failure("bad_args", "widget \(spec.id) has sizes \(spec.sizes.map(\.rawValue).joined(separator: ", ")), not \(size.rawValue)")
            }
        }
        // The renders share the command's time: each gets its share of what is left (the bot hears a result, not a
        // timeout, however many widgets and themes there are).
        let until = command.deadline.addingTimeInterval(-3.0)
        var left = specs.count * darks.count
        let browse = AgentBrowserSession.snapshotBrowseWait(command, renders: left)
        for dark in darks {
            let theme = self.appsTheme(dark: dark)
            var cells: [RelaySnapshotSheet.Cell] = []
            for spec in specs {
                let chosen = size ?? placed[spec.id]?.0 ?? spec.defaultSize
                let frame = metrics.glassSize(chosen)
                let share = min(browse.map { timeout + $0 } ?? timeout, until.timeIntervalSinceNow / Double(max(1, left)))
                left -= 1
                var shot: RelayOffscreenShot
                if share < 0.5 {
                    shot = RelayOffscreenShot(image: nil, size: frame, report: ["id": spec.id, "name": spec.name, "size": chosen.rawValue, "theme": dark ? "dark" : "light", "rendered": false, "reason": "no time left in the command"])
                } else if manager.usesNativeWidget(app: appId, spec: spec) {
                    shot = await manager.nativeWidgets.offscreenSnapshot(app: appId, spec: spec, size: chosen, frameSize: frame, theme: theme, version: nil, timeout: share)
                } else {
                    shot = await manager.widgets.offscreenSnapshot(app: appId, spec: spec, size: chosen, frameSize: frame, theme: theme.widgetTheme, timeout: share, versionSwitched: versionSwitched, browse: browse.map { min($0, max(0.5, share - 1.0)) })
                }
                shot.report["shown_in_tab"] = placed[spec.id]?.1 ?? false
                if let faceName {
                    shot.report["face"] = faceName
                }
                if let placedSize = placed[spec.id]?.0 {
                    shot.report["placed_size"] = placedSize.rawValue
                }
                reports.append(shot.report)
                cells.append(RelaySnapshotSheet.Cell(image: shot.image, size: frame, label: "\(spec.name) · \(chosen.rawValue.uppercased())\(spec.interactive ? " · interactive" : "")", card: .glass(RelayAppsGridMetrics.cornerRadius(chosen))))
            }
            columns.append(RelaySnapshotSheet.Column(dark: dark, cells: cells))
        }
        guard let sheet = RelaySnapshotSheet.compose(columns, maxPixels: 1800.0, maxScale: 2.0) else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        let rendered = reports.filter { ($0["rendered"] as? Bool) == true }.count
        var result = AgentBrowserResult(ok: rendered > 0, outcome: "rendered \(rendered) of \(reports.count) widget pictures offscreen (nothing shown on the person's screen); " + AgentBrowserSession.describeWidgets(reports), error: rendered > 0 ? nil : "not_rendered")
        result.imageJPEG = sheet.png
        result.imageMIME = "image/png"
        result.extra["widgets"] = reports
        result.extra["image_size"] = [Int(sheet.pixels.width), Int(sheet.pixels.height)]
        return result
    }

    private func pageSnapshot(_ command: AgentBrowserCommand, appId: String, darks: [Bool], versionSwitched: Bool) async -> AgentBrowserResult {
        let manager = self.apps
        guard manager.hasPage(appId) else {
            return .failure("no_page", "\(appId) is a widget-only app (relay.json \"page\": false): widget_snapshot shows its widgets")
        }
        var path = command.string("path") ?? "/"
        if !path.hasPrefix("/") {
            path = "/" + path
        }
        let bounds = self.screens?.windowContainerView?.bounds.size ?? UIScreen.main.bounds.size
        let frame = CGSize(width: max(320.0, bounds.width), height: max(480.0, bounds.height))
        let full = command.bool("full") ?? false
        let timeout = min(min(max((command.double("wait_ms") ?? 8000.0) / 1000.0, 1.0), 15.0), max(1.0, command.deadline.timeIntervalSinceNow / Double(max(1, darks.count)) - 3.0))
        let browse = AgentBrowserSession.snapshotBrowseWait(command, renders: darks.count)
        var columns: [RelaySnapshotSheet.Column] = []
        var reports: [[String: Any]] = []
        for dark in darks {
            let shot = await manager.widgets.offscreenPageSnapshot(app: appId, path: path, frameSize: frame, dark: dark, full: full, timeout: timeout, versionSwitched: versionSwitched, browse: browse)
            reports.append(shot.report)
            columns.append(RelaySnapshotSheet.Column(dark: dark, cells: [RelaySnapshotSheet.Cell(image: shot.image, size: shot.size, label: "\(appId)\(path)", card: .phone)]))
        }
        guard let sheet = RelaySnapshotSheet.compose(columns, maxPixels: 1600.0, maxScale: 1.5) else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        var page = reports.first ?? [:]
        if reports.count > 1 {
            page["theme"] = "both"
            page["errors"] = Array(Set(reports.flatMap { $0["errors"] as? [String] ?? [] })).sorted()
        }
        let rendered = (page["rendered"] as? Bool) ?? false
        let errors = (page["errors"] as? [String])?.count ?? 0
        var result = AgentBrowserResult(ok: rendered, outcome: rendered ? "rendered \(appId)\(path) offscreen (nothing shown on the person's screen): loaded in \(page["load_ms"] ?? "?") ms with \(errors) error\(errors == 1 ? "" : "s")" : "the page did not render: \(page["reason"] ?? "unknown")", error: rendered ? nil : "not_rendered")
        result.title = page["title"] as? String
        result.imageJPEG = sheet.png
        result.imageMIME = "image/png"
        result.extra["page"] = page
        result.extra["image_size"] = [Int(sheet.pixels.width), Int(sheet.pixels.height)]
        return result
    }

    /// `browse: true` on `app_snapshot` / `widget_snapshot`: how long each render may wait for the page's
    /// `relay.fetch` / `relay.browse` calls (`browse_wait_ms`, default 25 s, at most 60 s, and its share of the command's
    /// time); nil without it (`relay.browse` then answers `snapshot`, as before).
    static func snapshotBrowseWait(_ command: AgentBrowserCommand, renders: Int) -> TimeInterval? {
        guard command.bool("browse") == true else {
            return nil
        }
        let asked = min(max((command.double("browse_wait_ms") ?? 25000.0) / 1000.0, 1.0), 60.0)
        let share = command.deadline.timeIntervalSinceNow / Double(max(1, renders)) - 4.0
        return max(1.0, min(asked, share))
    }

    /// `app_log {app, last?, clear?, live?, picture?}` and `app_browse_debug {app?, url, wait_for?, fn?, session?, interactive?,
    /// timeout_ms?, screenshot?}` (docs/relay-agent-browser.md, "Debugging an app's data refresh"): only the app's own
    /// bot; without an app, a bot with at least one app on this device.
    func appDebugCommand(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let manager = self.apps
        var appId = command.string("app")?.lowercased() ?? ""
        if !appId.isEmpty {
            if manager.app(appId) == nil {
                await manager.pullNow(reason: "\(command.action) \(appId)")
            }
            guard let app = manager.app(appId) else {
                return .failure("app_not_found", "the device has no app \(appId) (deleted, or not this person's)")
            }
            guard app.botUserId == command.botUserId else {
                return .failure("not_your_app", "\(appId) was made by another bot")
            }
        } else if command.action == "app_log" {
            return .failure("bad_args", "app_log needs app (the app id)")
        } else {
            guard manager.apps.contains(where: { $0.botUserId == command.botUserId }) else {
                return .failure("not_allowed", "app_browse_debug without app needs a bot with an app on this device; pass app")
            }
            appId = "_debug"
        }
        if command.action == "app_log" {
            if command.bool("clear") == true {
                manager.native.activity.clear(app: appId)
                var result = AgentBrowserResult(ok: true, outcome: "cleared \(appId)'s activity log on the person's phone")
                result.extra = ["app": appId, "entries": [Any](), "count": 0]
                return result
            }
            let last = min(max(command.int("last") ?? 20, 1), RelayAppActivityLog.limit)
            let entries = manager.native.activity.entries(app: appId, last: last)
            // A snapshot's skipped relay.browse (code snapshot) is not a failed refresh.
            let failures = entries.filter { $0.kind != "log" && $0.code != "ok" && $0.code != "snapshot" }.count
            var result = AgentBrowserResult(ok: true, outcome: entries.isEmpty ? "\(appId) has no relay.fetch / relay.browse / relay.log activity on this phone yet" : "\(entries.count) entr\(entries.count == 1 ? "y" : "ies") of \(appId)'s native helper activity on the person's phone (oldest first), \(failures) not ok")
            result.extra = ["app": appId, "entries": entries.map { $0.json }, "count": entries.count]
            if command.bool("live") == true {
                // What the person sees of the app's tiles now (RelayWidgetHost.liveState): only this app's own tiles.
                let live = await manager.widgets.liveState(app: appId, picture: command.bool("picture") == true)
                result.extra["tiles"] = live.tiles
                result.outcome += live.tiles.isEmpty ? "; none of its tiles is in the Apps tab on this phone" : "; \(live.tiles.count) tile\(live.tiles.count == 1 ? "" : "s") as the person sees them"
                if let jpeg = live.jpeg {
                    result.imageJPEG = jpeg
                }
            }
            return result
        }
        guard let url = command.string("url"), !url.isEmpty else {
            return .failure("bad_args", "app_browse_debug needs url (an absolute http(s) URL)")
        }
        let timeoutMs = min(max(command.double("timeout_ms") ?? 30000.0, 1000.0), max(1000.0, (command.deadline.timeIntervalSinceNow - 6.0) * 1000.0))
        let run = await manager.native.debugBrowse(appId: appId, url: url, waitFor: command.string("wait_for"), fn: command.string("fn"), session: command.string("session"), interactive: command.bool("interactive") ?? false, timeoutMs: timeoutMs, screenshot: command.bool("screenshot") ?? true)
        let report = run.report
        let outcome = report["outcome"] as? String ?? "failed"
        let status = report["status"].map { "\($0)" } ?? "0"
        let title = (report["title"] as? String ?? "").prefix(80)
        var result = AgentBrowserResult(ok: true, outcome: "ran the hidden tab on the person's phone: \(outcome == "ok" ? "ok" : outcome) · HTTP \(status) · \"\(title)\"\((report["blockers"] as? [String]).map { $0.isEmpty ? "" : " · blockers \($0.joined(separator: ", "))" } ?? "")")
        result.url = report["url"] as? String
        result.title = report["title"] as? String
        result.extra = ["report": report]
        if let jpeg = run.jpeg {
            result.imageJPEG = jpeg
        }
        return result
    }
}

// MARK: - client_location (docs/relay-location-widgets.md)

extension AgentBrowserSession {
    /// The phone's current location, once (`{accuracy: best|approximate, max_age_ms, timeout_ms}`) → `{lat, lon,
    /// accuracy_m, at}` or `location_denied | location_unavailable | location_timeout`. The only permission is the OS
    /// prompt, which iOS shows only while Relay is in front (otherwise a never-asked phone answers denied at once).
    @MainActor
    static func locationCommand(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let maxAge = Double(command.int("max_age_ms") ?? 60_000) / 1000.0
        let timeout = Double(command.int("timeout_ms") ?? 12_000) / 1000.0
        let options = RelayAppLocation.Options(highAccuracy: command.string("accuracy") != "approximate", maxAge: max(0.0, maxAge), timeout: min(30.0, max(3.0, timeout)), mayAsk: UIApplication.shared.applicationState == .active)
        switch await RelayAppLocation.shared.current(options) {
        case let .success(fix):
            var result = AgentBrowserResult(ok: true, outcome: "location")
            result.extra["lat"] = fix.latitude
            result.extra["lon"] = fix.longitude
            result.extra["accuracy_m"] = Int(fix.accuracy.rounded())
            result.extra["at"] = fix.timestamp
            return result
        case let .failure(failure):
            return .failure("location_" + failure.rawValue, failure.message)
        }
    }
}
