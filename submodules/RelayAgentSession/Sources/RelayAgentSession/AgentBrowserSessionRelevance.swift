import Foundation
import UIKit
import RelayAgentBrowser
import RelayAppsCore

/// A bot's look at widget relevance on the person's device (design §6.5; the contract: SPEC.md §8), claimed at once
/// like the other snapshots: no prompt, nothing on the person's screen changes, nothing written to the real log, state,
/// counters or report (hypothetical inputs are evaluated in memory and dropped).
///
/// - `relevance_explain {target, at?, surface?, with?, bot}`: the rule trace of one of the bot's targets as at `at`,
///   with the person's choices, the inputs and where it sits on the surface.
/// - `relevance_snapshot {surface, at?, theme?, with?, bot}`: the surface composed as at `at` and rendered offscreen;
///   only the bot's own tiles are drawn (its widgets in their faces then), every other tile is a grey placeholder.
/// - `widget_snapshot … face=<name>` (AgentBrowserSessionSnapshots): a widget drawn in one of its faces.
///
/// The plugin has checked the targets (only the bot's own) and turned times into ms.
extension AgentBrowserSession {
    static let relevanceActions: Set<String> = ["relevance_explain", "relevance_snapshot"]
    static let relevanceFeatures = ["relevance_explain", "relevance_snapshot", "widget_snapshot_face"]

    private func relevanceTarget(_ command: AgentBrowserCommand) -> Checked<RelevanceTarget> {
        guard let key = command.string("target"), let target = RelevanceTarget(key: key.hasPrefix("hub:") ? key : key.lowercased()) else {
            return .refused(.failure("bad_args", "target is widget:<app>/<widget>, app:<app> or hub:<bot>.<slug>"))
        }
        let bot = command.botUserId
        switch target {
        case let .widget(app, _), let .icon(app):
            guard let summary = self.apps.app(app), summary.botUserId == bot else {
                return .refused(.failure("not_found", "the device has no app \(app) of yours"))
            }
            return .ok(target)
        case let .hub(id):
            let full = id.hasPrefix("\(bot).") ? id : "\(bot).\(id)"
            guard RelayHubStore.store(for: self.apps).widgets.contains(where: { $0.id == full }) else {
                return .refused(.failure("not_found", "the device has no Hub widget \(id) of yours"))
            }
            return .ok(.hub(id: full))
        }
    }

    private func relevanceInputs(_ command: AgentBrowserCommand, relevance: RelayAppsRelevance) -> Checked<(at: Date?, overlay: RelevanceEngine.Overlay?)> {
        var at: Date?
        if let ms = command.double("at") {
            guard ms.isFinite else {
                return .refused(.failure("bad_args", "at is ms since the epoch"))
            }
            at = Date(timeIntervalSince1970: ms / 1000)
        } else if let raw = command.string("at") {
            guard let date = RelayAppsRelevance.instant(raw, now: relevance.engine.now) else {
                return .refused(.failure("bad_args", "at is ms since the epoch"))
            }
            at = date
        }
        switch relevance.overlay(command.jsonArgs["with"] ?? command.string("with"), bot: command.botUserId, at: at ?? relevance.engine.now) {
        case let .success(overlay):
            return .ok((at, overlay))
        case let .failure(problem):
            return .refused(.failure("bad_args", problem.message))
        }
    }

    private func relevanceDevice(_ relevance: RelayAppsRelevance) -> [String: Any] {
        let device = relevance.engine.device
        return ["id": device.id, "name": UIDevice.current.name, "form": device.form, "platform": device.platform, "tz": TimeZone.current.identifier]
    }

    func runRelevanceCommand(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        let started = Date()
        let relevance = RelayAppsRelevance.relevance(for: self.apps)
        if self.apps.lastSync == nil {
            await self.apps.pullNow(reason: command.action)
        }
        await relevance.syncNow(reason: command.action)
        var result: AgentBrowserResult
        switch command.action {
        case "relevance_explain":
            result = await self.relevanceExplain(command, relevance: relevance)
        case "relevance_snapshot":
            result = await self.relevanceSnapshot(command, relevance: relevance)
        default:
            result = .failure("bad_args", "unknown relevance command \(command.action)")
        }
        if !result.ok {
            result.extra["detail"] = result.outcome
        }
        result.extra["device"] = self.relevanceDevice(relevance)
        result.extra["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        self.debugEvents.append("relevance \(command.action) \(command.id.prefix(8)): \(result.ok ? "ok" : (result.error ?? "failed"))")
        return result
    }

    // MARK: relevance_explain

    private func relevanceExplain(_ command: AgentBrowserCommand, relevance: RelayAppsRelevance) async -> AgentBrowserResult {
        let target: RelevanceTarget
        switch self.relevanceTarget(command) {
        case let .ok(value): target = value
        case let .refused(failure): return failure
        }
        let inputs: (at: Date?, overlay: RelevanceEngine.Overlay?)
        switch self.relevanceInputs(command, relevance: relevance) {
        case let .ok(value): inputs = value
        case let .refused(failure): return failure
        }
        var surface = RelevanceSurface.apps
        if case .hub = target {
            surface = .hub
        }
        if let raw = command.string("surface") {
            guard let parsed = RelevanceSurface(rawValue: raw) else {
                return .failure("bad_args", "surface is apps or hub")
            }
            surface = parsed
        }
        let at = inputs.at ?? relevance.engine.now
        var explain = relevance.engine.explain(target, surface: surface, at: at, overlay: inputs.overlay)
        if let app = target.app, var inputsOut = explain["inputs"] as? [String: Any] {
            inputsOut["state_etag"] = relevance.stateEtag(app) ?? NSNull()
            explain["inputs"] = inputsOut
        }
        // Where it sits on that surface (absent when hidden).
        let verdicts = relevance.engine.verdictsAt(at, surface: surface, overlay: inputs.overlay)
        if surface == .apps {
            if let place = self.appsComposition(relevance, verdicts: verdicts, bot: command.botUserId).placed[target.key] {
                explain["composition"] = ["surface": "apps", "section": place.section, "position": place.position]
            }
        } else if let place = await self.hubComposition(relevance, verdicts: verdicts, scenes: relevance.engine.activeScenesAt(at, overlay: inputs.overlay)).placed[target.key] {
            explain["composition"] = ["surface": "hub", "section": place.section, "position": place.position]
        }
        explain["engine"] = ["ir": Relex.irVersion, "version": RelevanceEngine.version]
        let verdict = explain["verdict"] as? [String: Any] ?? [:]
        var result = AgentBrowserResult(ok: true, outcome: "\(target.key) on \(surface.rawValue): \((verdict["show"] as? Bool) == true ? "shown" : "hidden") by \(verdict["by"] ?? "?")\((verdict["rule"] as? String).map { " (\($0))" } ?? "")")
        for (key, value) in explain {
            result.extra[key] = value
        }
        return result
    }

    // MARK: Compositions

    private struct Placement {
        var section: String
        var position: Int
    }

    private struct AppsLayout {
        var composition: RelayAppsRelevance.AppsComposition
        var placed: [String: Placement]
        var verdicts: [String: RelevanceVerdict]
    }

    private func appsComposition(_ relevance: RelayAppsRelevance, verdicts: [RelevanceTarget: RelevanceVerdict], bot: String) -> AppsLayout {
        var byKey: [String: RelevanceVerdict] = [:]
        for (target, v) in verdicts {
            byKey[target.key] = v
        }
        let composed = relevance.composeApps(relevance.appsItems(), layout: self.apps.layout, verdicts: byKey)
        var placed: [String: Placement] = [:]
        for (index, item) in composed.items.enumerated() {
            guard let key = RelevanceEngine.target(of: item)?.key else { continue }
            let v = byKey[key]
            let section = composed.pinned.contains(key) ? "pinned" : composed.promoted.contains(key) ? "promoted" : (v?.isDemoted == true && relevance.suggestionsOnTop ? "demoted" : "normal")
            placed[key] = Placement(section: section, position: index)
        }
        return AppsLayout(composition: composed, placed: placed, verdicts: byKey)
    }

    private struct HubLayout {
        var composition: RelevanceCompose.HubResult
        var placed: [String: Placement]
        var verdicts: [String: RelevanceVerdict]
        var capacity: Int
    }

    private func hubComposition(_ relevance: RelayAppsRelevance, verdicts: [RelevanceTarget: RelevanceVerdict], scenes: [String: RelevanceActiveScene]) async -> HubLayout {
        let store = RelayHubStore.store(for: self.apps)
        let person = relevance.engine.person.state
        let tiles = store.tiles().map(\.widget)
        let ordered = tiles + store.widgets.filter { w in !tiles.contains { $0.id == w.id } }
        let items = ordered.filter { !$0.muted }.map { w in
            RelevanceCompose.HubTile(id: w.id, bot: w.bot, slug: w.slug, sizes: w.sizes.map(\.rawValue), size: w.size.rawValue, pinned: person.isPinned(RelevanceTarget.hub(id: w.id).key), personSize: store.layout.sizes[w.id]?.rawValue)
        }
        var byId: [String: RelevanceVerdict] = [:]
        for (target, v) in verdicts {
            if case let .hub(id) = target {
                byId[id] = v
            }
        }
        let capacity = relevance.engine.device.form == "tablet" ? RelevanceCompose.HubOptions.tabletCapacity : RelevanceCompose.HubOptions.phoneCapacity
        let composed = RelevanceCompose.hub(items, verdicts: byId, options: .init(capacity: capacity, scenes: scenes))
        var placed: [String: Placement] = [:]
        for (index, tile) in composed.tiles.enumerated() {
            placed[RelevanceTarget.hub(id: tile.id).key] = Placement(section: tile.section.rawValue, position: index)
        }
        for (index, tile) in composed.more.enumerated() {
            placed[RelevanceTarget.hub(id: tile.id).key] = Placement(section: "more", position: composed.tiles.count + index)
        }
        return HubLayout(composition: composed, placed: placed, verdicts: byId, capacity: capacity)
    }

    // MARK: relevance_snapshot

    private func relevanceSnapshot(_ command: AgentBrowserCommand, relevance: RelayAppsRelevance) async -> AgentBrowserResult {
        guard let surface = RelevanceSurface(rawValue: command.string("surface") ?? "apps") else {
            return .failure("bad_args", "surface is apps or hub")
        }
        let inputs: (at: Date?, overlay: RelevanceEngine.Overlay?)
        switch self.relevanceInputs(command, relevance: relevance) {
        case let .ok(value): inputs = value
        case let .refused(failure): return failure
        }
        let dark: Bool
        switch (command.string("theme") ?? "").lowercased() {
        case "dark": dark = true
        case "light": dark = false
        case "": dark = self.presentation?.appsTheme?.isDark ?? false
        default: return .failure("bad_args", "theme is light or dark")
        }
        let at = inputs.at ?? relevance.engine.now
        let verdicts = relevance.engine.verdictsAt(at, surface: surface, overlay: inputs.overlay)
        let bot = command.botUserId
        var result: AgentBrowserResult
        if surface == .apps {
            result = await self.appsRelevanceSnapshot(command, relevance: relevance, verdicts: verdicts, dark: dark)
        } else {
            result = await self.hubRelevanceSnapshot(command, relevance: relevance, verdicts: verdicts, scenes: relevance.engine.activeScenesAt(at, overlay: inputs.overlay), dark: dark)
        }
        result.extra["rendered_on"] = relevance.engine.device.form == "tablet" ? "tablet" : "phone"
        result.extra["surface"] = surface.rawValue
        result.extra["at"] = Relex.int64(at.timeIntervalSince1970 * 1000)
        result.extra["theme"] = dark ? "dark" : "light"
        var own: [String: Any] = [:]
        for (target, v) in verdicts where self.ownsTarget(target, bot: bot) {
            own[target.key] = RelevanceEngine.verdictObject(v)
        }
        result.extra["verdicts"] = own
        return result
    }

    private func ownsTarget(_ target: RelevanceTarget, bot: String) -> Bool {
        switch target {
        case let .widget(app, _), let .icon(app):
            return self.apps.app(app)?.botUserId == bot
        case let .hub(id):
            return id.hasPrefix("\(bot).")
        }
    }

    /// `#2a9df4` → a colour.
    static func color(hex raw: String) -> UIColor? {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return UIColor(red: CGFloat((value >> 16) & 0xff) / 255.0, green: CGFloat((value >> 8) & 0xff) / 255.0, blue: CGFloat(value & 0xff) / 255.0, alpha: 1.0)
    }

    /// A grey placeholder of a tile's size, or the bot's own app icon (its colour and emoji).
    private static func placeholder(_ size: CGSize, color: UIColor = .systemGray4, text: String = "") -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: min(size.width, size.height) * 0.22).fill()
            guard !text.isEmpty else { return }
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: min(size.height * 0.4, 28.0), weight: .semibold), .foregroundColor: UIColor.white]
            let textSize = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(at: CGPoint(x: (size.width - textSize.width) / 2.0, y: (size.height - textSize.height) / 2.0), withAttributes: attributes)
        }
    }

    private func appsTheme(dark: Bool, fallback: Bool) -> RelayAppsTheme {
        if let current = self.presentation?.appsTheme, current.isDark == dark {
            return current
        }
        return RelayAppsTheme.system(dark: dark)
    }

    /// One tile of the Apps picture: where the grid packs it and what is drawn there.
    private struct GridTile {
        var frame: CGRect
        var image: UIImage?
        var radius: CGFloat
        var label: String?
        var badge: Int
        var mine: Bool
    }

    private func appsRelevanceSnapshot(_ command: AgentBrowserCommand, relevance: RelayAppsRelevance, verdicts: [RelevanceTarget: RelevanceVerdict], dark: Bool) async -> AgentBrowserResult {
        let manager = self.apps
        let bot = command.botUserId
        let layout = self.appsComposition(relevance, verdicts: verdicts, bot: bot)
        let composed = layout.composition
        let metrics = self.widgetMetrics()
        let theme = self.appsTheme(dark: dark, fallback: false)
        let until = command.deadline.addingTimeInterval(-3.0)
        let timeout = min(max((command.double("wait_ms") ?? 4000.0) / 1000.0, 1.0), 8.0)
        // The grid's own packing at the device's width (RelayAppsGridLayout): columns, rows of icon height.
        let items = Array(composed.items.prefix(96))
        let placements = RelayAppsGridPacker.pack(items.map(\.span), columns: metrics.columns)
        let gutter = RelayAppsGridMetrics.gutter
        func frame(_ p: RelayAppsGridPacker.Placement) -> CGRect {
            let x = gutter + CGFloat(p.column) * (metrics.columnWidth + gutter)
            let y = CGFloat(p.row) * (RelayAppsGridMetrics.iconRowHeight + RelayAppsGridMetrics.rowGap)
            return CGRect(x: x, y: y, width: metrics.spanWidth(p.columns), height: metrics.rowsHeight(p.rows))
        }
        // The picture: from the top (positions matter there) down to the bot's last tile and a row more, at least a
        // screen, at most `max_height` (default two screens).
        let screen = self.screens?.windowContainerView?.bounds.height ?? UIScreen.main.bounds.height
        let cap = min(max(command.double("max_height") ?? screen * 2.0, 400.0), 6000.0)
        var bottom = screen
        for (index, item) in items.enumerated() {
            if let target = RelevanceEngine.target(of: item), self.ownsTarget(target, bot: bot) {
                bottom = max(bottom, frame(placements[index]).maxY + RelayAppsGridMetrics.iconRowHeight)
            }
        }
        let height = min(bottom, cap)
        // The bot's widgets draw the faces they would have then (only offscreen pages read these).
        var faces: [String: [String: Any]] = [:]
        for (target, v) in verdicts where self.ownsTarget(target, bot: bot) {
            if let key = target.widgetKey {
                faces[key] = RelayAppsRelevance.faceJSON(v, by: nil)
            }
        }
        relevance.snapshotFaces = faces
        defer { relevance.snapshotFaces = [:] }
        var left = max(1, items.enumerated().filter { index, item in
            if case let .widget(app, _, _) = item { return manager.app(app)?.botUserId == bot && frame(placements[index]).minY < height }
            return false
        }.count)
        var drawn: [GridTile] = []
        var tiles: [[String: Any]] = []
        var failed = 0
        for (index, item) in items.enumerated() {
            let target = RelevanceEngine.target(of: item)
            let own = target.map { self.ownsTarget($0, bot: bot) } ?? false
            var slot = frame(placements[index])
            let inPicture = slot.minY < height
            var tile: [String: Any] = ["position": index, "mine": own]
            if !inPicture {
                tile["in_picture"] = false
            }
            switch item {
            case .browser, .app:
                tile["size"] = "icon"
                let icon = CGRect(x: slot.midX - RelayAppsGridMetrics.iconSize / 2.0, y: slot.minY + 6.0, width: RelayAppsGridMetrics.iconSize, height: RelayAppsGridMetrics.iconSize)
                if case let .app(id) = item, own, let app = manager.app(id) {
                    let text = (app.icon?.isEmpty == false ? app.icon : nil) ?? String(app.name.prefix(1)).uppercased()
                    drawn.append(GridTile(frame: icon, image: AgentBrowserSession.placeholder(icon.size, color: app.color.flatMap { AgentBrowserSession.color(hex: $0) } ?? .systemIndigo, text: text), radius: 14.0, label: app.name, badge: index, mine: true))
                } else {
                    drawn.append(GridTile(frame: icon, image: nil, radius: 14.0, label: nil, badge: index, mine: false))
                }
            case let .widget(appId, widget, size):
                tile["size"] = size.rawValue
                slot = CGRect(origin: slot.origin, size: metrics.glassSize(size))
                if own, inPicture, let spec = manager.layout.widget(appId, widget) {
                    let share = min(timeout, until.timeIntervalSinceNow / Double(left))
                    left = max(1, left - 1)
                    var shot: RelayOffscreenShot
                    if share < 0.5 {
                        shot = RelayOffscreenShot(image: nil, size: slot.size, report: ["rendered": false, "reason": "no time left in the command"])
                    } else if manager.usesNativeWidget(app: appId, spec: spec) {
                        shot = await manager.nativeWidgets.offscreenSnapshot(app: appId, spec: spec, size: size, frameSize: slot.size, theme: theme, version: nil, timeout: share)
                    } else {
                        shot = await manager.widgets.offscreenSnapshot(app: appId, spec: spec, size: size, frameSize: slot.size, theme: theme.widgetTheme, timeout: share)
                    }
                    if (shot.report["rendered"] as? Bool) != true {
                        failed += 1
                    }
                    tile["rendered"] = (shot.report["rendered"] as? Bool) == true
                    drawn.append(GridTile(frame: slot, image: shot.image, radius: RelayAppsGridMetrics.cornerRadius(size), label: nil, badge: index, mine: true))
                } else {
                    drawn.append(GridTile(frame: slot, image: nil, radius: RelayAppsGridMetrics.cornerRadius(size), label: nil, badge: index, mine: own))
                }
            }
            if own, let key = target?.key {
                let v = layout.verdicts[key]
                tile["target"] = key
                tile["section"] = layout.placed[key]?.section ?? "normal"
                tile["priority"] = v?.priority ?? 50
                tile["reason"] = v?.reason ?? NSNull()
                tile["promoted"] = composed.promoted.contains(key)
                tile["pinned"] = composed.pinned.contains(key)
            } else {
                tile["target"] = NSNull()
            }
            tiles.append(tile)
        }
        let hidden = composed.hidden.filter { RelevanceTarget(key: $0.key).map { self.ownsTarget($0, bot: bot) } ?? false }
        let width = metrics.width + gutter * 2.0
        let shown = drawn.filter { $0.frame.minY < height }
        // The tiles that start in the picture are drawn whole (with an icon's name under it).
        let content = (shown.map { $0.frame.maxY + ($0.label == nil ? 0.0 : 20.0) }.max() ?? 0.0) + 4.0
        guard let picture = AgentBrowserSession.gridPicture(shown, size: CGSize(width: width, height: content), dark: dark, hiddenRow: hidden.isEmpty ? nil : "\(hidden.count) of yours hidden for now") else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        let cut = tiles.filter { ($0["in_picture"] as? Bool) == false }.count
        var result = AgentBrowserResult(ok: true, outcome: "the Apps tab as composed then, at the device's width: \(tiles.count) tiles, \(tiles.filter { ($0["mine"] as? Bool) == true }.count) of yours, \(hidden.count) of yours hidden for now\(failed > 0 ? ", \(failed) of your widgets did not render" : "")\(cut > 0 ? "; the picture stops after \(tiles.count - cut) tiles (max_height)" : "") (offscreen; nothing shown on the person's screen)")
        result.imageJPEG = picture.png
        result.imageMIME = "image/png"
        result.extra["tiles"] = tiles
        result.extra["hidden"] = hidden.map { ["target": $0.key, "by": $0.by.rawValue, "reason": $0.reason ?? NSNull(), "until": $0.until.map { Relex.int64($0) as Any } ?? NSNull()] as [String: Any] }
        result.extra["image_size"] = [Int(picture.pixels.width), Int(picture.pixels.height)]
        return result
    }

    /// The Apps picture: the tiles where the grid puts them over a Relay-like backdrop; the bot's own drawn, the others
    /// grey; each with its position (from 0) in a small badge.
    private static func gridPicture(_ tiles: [GridTile], size: CGSize, dark: Bool, hiddenRow: String?) -> (png: Data, pixels: CGSize)? {
        let top: CGFloat = 16.0
        let footer: CGFloat = hiddenRow == nil ? 16.0 : 56.0
        let canvas = CGSize(width: size.width, height: size.height + top + footer)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1.0, min(2.0, floor(4000.0 / max(canvas.width, canvas.height) * 4.0) / 4.0))
        format.opaque = true
        let ink = dark ? UIColor(white: 0.9, alpha: 1.0) : UIColor(white: 0.15, alpha: 1.0)
        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
            let colors = dark
                ? [UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1.0), UIColor(red: 0.20, green: 0.10, blue: 0.24, alpha: 1.0)]
                : [UIColor(red: 0.86, green: 0.92, blue: 1.0, alpha: 1.0), UIColor(red: 0.98, green: 0.88, blue: 0.93, alpha: 1.0)]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: [0.0, 1.0]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: canvas.width, y: canvas.height), options: [])
            }
            for tile in tiles {
                let rect = tile.frame.offsetBy(dx: 0.0, dy: top)
                let path = UIBezierPath(roundedRect: rect, cornerRadius: tile.radius)
                if let picture = tile.image {
                    (dark ? UIColor(white: 1.0, alpha: 0.10) : UIColor(white: 1.0, alpha: 0.55)).setFill()
                    path.fill()
                    context.cgContext.saveGState()
                    path.addClip()
                    picture.draw(in: CGRect(origin: rect.origin, size: CGSize(width: rect.width, height: rect.width * picture.size.height / max(1.0, picture.size.width))))
                    context.cgContext.restoreGState()
                } else {
                    (dark ? UIColor(white: 0.5, alpha: 0.35) : UIColor(white: 0.55, alpha: 0.30)).setFill()
                    path.fill()
                    if tile.mine {
                        ("not rendered" as NSString).draw(at: CGPoint(x: rect.minX + 10.0, y: rect.minY + 10.0), withAttributes: [.font: UIFont.systemFont(ofSize: 12.0), .foregroundColor: ink])
                    }
                }
                if tile.mine {
                    UIColor.systemBlue.setStroke()
                    path.lineWidth = 2.0
                    path.stroke()
                }
                if let label = tile.label {
                    let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 11.0, weight: .medium), .foregroundColor: ink]
                    let width = (label as NSString).size(withAttributes: attributes).width
                    (label as NSString).draw(at: CGPoint(x: rect.midX - min(width, rect.width + 30.0) / 2.0, y: rect.maxY + 4.0), withAttributes: attributes)
                }
                let badge = "\(tile.badge)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .bold), .foregroundColor: UIColor.white]
                let text = badge.size(withAttributes: attributes)
                let pill = CGRect(x: rect.minX - 4.0, y: rect.minY - 4.0, width: max(16.0, text.width + 8.0), height: 16.0)
                (tile.mine ? UIColor.systemBlue : UIColor(white: 0.35, alpha: 0.9)).setFill()
                UIBezierPath(roundedRect: pill, cornerRadius: 8.0).fill()
                badge.draw(at: CGPoint(x: pill.midX - text.width / 2.0, y: pill.midY - text.height / 2.0), withAttributes: attributes)
            }
            if let hiddenRow {
                let rect = CGRect(x: RelayAppsGridMetrics.gutter, y: top + size.height + 8.0, width: size.width - RelayAppsGridMetrics.gutter * 2.0, height: 36.0)
                (dark ? UIColor(white: 1.0, alpha: 0.10) : UIColor(white: 1.0, alpha: 0.55)).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 12.0).fill()
                ("\(hiddenRow) ›" as NSString).draw(at: CGPoint(x: rect.minX + 12.0, y: rect.minY + 10.0), withAttributes: [.font: UIFont.systemFont(ofSize: 13.0, weight: .medium), .foregroundColor: ink])
            }
        }
        guard let png = image.pngData() else {
            return nil
        }
        return (png, CGSize(width: canvas.width * format.scale, height: canvas.height * format.scale))
    }

    private func hubRelevanceSnapshot(_ command: AgentBrowserCommand, relevance: RelayAppsRelevance, verdicts: [RelevanceTarget: RelevanceVerdict], scenes: [String: RelevanceActiveScene], dark: Bool) async -> AgentBrowserResult {
        guard self.runsHubSnapshots else {
            return .failure("render_failed", "this client does not run Telegram-format widgets")
        }
        let store = RelayHubStore.store(for: self.apps)
        if store.featureEnabled != true {
            await store.pullNow(reason: "relevance_snapshot")
        }
        let bot = command.botUserId
        let layout = await self.hubComposition(relevance, verdicts: verdicts, scenes: scenes)
        let composed = layout.composition
        let width = self.screens?.windowContainerView?.bounds.width ?? UIScreen.main.bounds.width
        let metrics = RelayHubMetrics(width: min(width, 640.0))
        let theme = RelayAppsTheme.system(dark: dark)
        let until = command.deadline.addingTimeInterval(-3.0)
        var left = max(1, composed.tiles.filter { $0.bot == bot }.count)
        var cells: [RelaySnapshotSheet.Cell] = []
        var tiles: [[String: Any]] = []
        for (index, tile) in composed.tiles.enumerated() {
            let size = RelayHubSize(rawValue: tile.size) ?? .s
            let frame = metrics.tileSize(size)
            guard tile.bot == bot, let widget = store.widgets.first(where: { $0.id == tile.id }) else {
                cells.append(RelaySnapshotSheet.Cell(image: AgentBrowserSession.placeholder(frame), size: frame, label: "\(index)", card: .glass(RelayHubMetrics.cornerRadius)))
                tiles.append(["target": NSNull(), "mine": false, "position": index, "size": tile.size])
                continue
            }
            let share = min(4.0, until.timeIntervalSinceNow / Double(left))
            left = max(1, left - 1)
            let shot = share < 0.5 ? RelayOffscreenShot(image: nil, size: frame, report: ["rendered": false]) : await store.host.offscreenSnapshot(widget, size: frame, theme: theme, timeout: share)
            cells.append(RelaySnapshotSheet.Cell(image: shot.image, size: frame, label: "\(index). \(widget.title.isEmpty ? widget.slug : widget.title) · \(tile.size.uppercased())", card: .glass(RelayHubMetrics.cornerRadius)))
            let key = RelevanceTarget.hub(id: tile.id).key
            tiles.append(["target": key, "mine": true, "position": index, "size": tile.size, "section": tile.section.rawValue, "priority": tile.priority, "reason": tile.reason ?? NSNull(), "promoted": tile.priority >= RelevanceVerdict.promotedPriority, "pinned": tile.section == .pinned])
        }
        let more = composed.more.filter { $0.bot == bot }
        let hidden = composed.hidden.filter { $0.key.hasPrefix("\(bot).") }
        guard let sheet = RelaySnapshotSheet.compose([RelaySnapshotSheet.Column(dark: dark, cells: cells.isEmpty ? [RelaySnapshotSheet.Cell(image: nil, size: metrics.tileSize(.m), label: "Nothing in the Hub then", card: .glass(RelayHubMetrics.cornerRadius))] : cells)], maxPixels: 2000.0, maxScale: 2.0) else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        var result = AgentBrowserResult(ok: true, outcome: "the Hub as it would open then: \(tiles.count) tiles (\(composed.units) of \(layout.capacity) units), \(more.count) of yours under More, \(hidden.count) of yours hidden (offscreen; nothing shown on the person's screen)")
        result.imageJPEG = sheet.png
        result.imageMIME = "image/png"
        result.extra["tiles"] = tiles
        result.extra["more"] = more.map { ["target": RelevanceTarget.hub(id: $0.id).key, "priority": $0.priority, "size": $0.size] as [String: Any] }
        result.extra["hidden"] = hidden.map { ["target": RelevanceTarget.hub(id: $0.key).key, "by": $0.by.rawValue, "reason": $0.reason ?? NSNull(), "until": $0.until.map { Relex.int64($0) as Any } ?? NSNull()] as [String: Any] }
        result.extra["units"] = ["used": composed.units, "capacity": layout.capacity]
        if let scene = scenes[bot] {
            result.extra["scene"] = ["id": scene.id, "name": scene.name]
        }
        result.extra["image_size"] = [Int(sheet.pixels.width), Int(sheet.pixels.height)]
        return result
    }
}

/// A checked argument, or the answer refusing it.
enum Checked<Value> {
    case ok(Value)
    case refused(AgentBrowserResult)
}
