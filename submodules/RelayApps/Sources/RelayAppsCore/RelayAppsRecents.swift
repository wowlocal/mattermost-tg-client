import Foundation
import UIKit

/// What the person used last (docs/relay-nav-activity-hub.md §3): the last 8 apps and the last 4 widgets, newest
/// first, for the launcher menu (the Apps button's long press, the composer's Apps icon). Fed by an app screen
/// appearing, a card opening and an interactive widget's use; per device, in `relay-apps/<account>/recents.json`.
public struct RelayAppsRecentsState: Codable, Equatable {
    public static let maxApps = 8
    public static let maxWidgets = 4

    public struct Widget: Codable, Equatable, Hashable {
        public var app: String
        public var widget: String

        public init(app: String, widget: String) {
            self.app = app
            self.widget = widget
        }
    }

    /// App ids, newest first.
    public var apps: [String] = []
    /// Widgets, newest first.
    public var widgets: [Widget] = []

    public init(apps: [String] = [], widgets: [Widget] = []) {
        self.apps = apps
        self.widgets = widgets
    }

    /// The app was used: it moves to the front.
    public mutating func noteApp(_ id: String) {
        self.apps.removeAll { $0 == id }
        self.apps.insert(id, at: 0)
        if self.apps.count > RelayAppsRecentsState.maxApps {
            self.apps.removeLast(self.apps.count - RelayAppsRecentsState.maxApps)
        }
    }

    /// A widget was used: it moves to the front (and its app counts as used).
    public mutating func noteWidget(app: String, widget: String) {
        let entry = Widget(app: app, widget: widget)
        self.widgets.removeAll { $0 == entry }
        self.widgets.insert(entry, at: 0)
        if self.widgets.count > RelayAppsRecentsState.maxWidgets {
            self.widgets.removeLast(self.widgets.count - RelayAppsRecentsState.maxWidgets)
        }
    }

    /// Drops apps (and their widgets) that are gone, and widgets their app no longer has.
    public mutating func prune(apps existing: Set<String>, widgets existingWidgets: Set<Widget>) {
        self.apps.removeAll { !existing.contains($0) }
        self.widgets.removeAll { !existing.contains($0.app) || !existingWidgets.contains($0) }
    }
}

/// The launcher menu's content: what to show, in order (pure; `RelayAppsRecents.launcher` fills it from the manager).
public struct RelayAppsLauncherModel: Equatable {
    /// Up to two widgets shown as peeks (their snapshots).
    public var widgetPeeks: [RelayAppsRecentsState.Widget]
    /// Up to four apps.
    public var apps: [String]

    public init(widgetPeeks: [RelayAppsRecentsState.Widget], apps: [String]) {
        self.widgetPeeks = widgetPeeks
        self.apps = apps
    }

    public static let maxPeeks = 2
    public static let maxApps = 4

    /// `available`: the apps that can open (with a page), each with its `updatedAt`; `widgets`: the widgets that exist
    /// (in the Apps tab's order); `recents`: what was used. Recent widgets and apps first; with no recent apps, the
    /// bots' apps newest first; with no recent widgets, the tab's first widgets. `bot`: only that bot's apps (the
    /// bot DM's Apps pill), its widgets last used first.
    public static func make(recents: RelayAppsRecentsState, available: [(id: String, updatedAt: Int64)], widgets: [RelayAppsRecentsState.Widget], maxApps: Int = RelayAppsLauncherModel.maxApps, maxPeeks: Int = RelayAppsLauncherModel.maxPeeks) -> RelayAppsLauncherModel {
        let availableIds = Set(available.map(\.id))
        let widgetSet = Set(widgets)
        var peeks = recents.widgets.filter { widgetSet.contains($0) }
        for widget in widgets where peeks.count < maxPeeks && !peeks.contains(widget) {
            peeks.append(widget)
        }
        var apps = recents.apps.filter { availableIds.contains($0) }
        let newestFirst = available.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }
        for app in newestFirst where apps.count < maxApps && !apps.contains(app.id) {
            apps.append(app.id)
        }
        return RelayAppsLauncherModel(widgetPeeks: Array(peeks.prefix(maxPeeks)), apps: Array(apps.prefix(maxApps)))
    }
}

/// The recents of one account: kept on disk, fed by the manager's hooks (chained, so the browsing context's stay).
@MainActor
public final class RelayAppsRecents {
    private static var all: [RelayAppsAccountKey: RelayAppsRecents] = [:]

    /// The recents of `manager`'s account, attached to its hooks on first use.
    public static func recents(for manager: RelayAppsManager) -> RelayAppsRecents {
        if let existing = self.all[manager.account] {
            return existing
        }
        let recents = RelayAppsRecents(manager: manager)
        self.all[manager.account] = recents
        return recents
    }

    public private(set) var state: RelayAppsRecentsState
    private weak var manager: RelayAppsManager?
    private let file: URL

    private init(manager: RelayAppsManager) {
        self.manager = manager
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("relay-apps/\(manager.account.rawValue)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.file = directory.appendingPathComponent("recents.json")
        if let data = try? Data(contentsOf: self.file), let state = try? JSONDecoder().decode(RelayAppsRecentsState.self, from: data) {
            self.state = state
        } else {
            self.state = RelayAppsRecentsState()
        }
        self.attach(manager)
    }

    /// Chains onto the manager's hooks: whoever set them before (the browsing context) still gets every call, and
    /// whoever sets them later should chain the same way (`RelayAgentBrowserCoordinator` does).
    private func attach(_ manager: RelayAppsManager) {
        let previousAppearance = manager.onScreenAppearance
        manager.onScreenAppearance = { [weak self] appId, shown in
            previousAppearance?(appId, shown)
            if shown {
                self?.noteApp(appId)
            }
        }
        let previousWidget = manager.onWidgetUsed
        manager.onWidgetUsed = { [weak self] appId in
            previousWidget?(appId)
            self?.noteApp(appId)
        }
    }

    public func noteApp(_ id: String) {
        self.state.noteApp(id)
        self.save()
    }

    public func noteWidget(app: String, widget: String) {
        self.state.noteWidget(app: app, widget: widget)
        self.state.noteApp(app)
        self.save()
    }

    /// The launcher menu for the account (`bot`: only that bot's apps and widgets).
    public func launcher(bot: String? = nil) -> RelayAppsLauncherModel {
        guard let manager = self.manager else {
            return RelayAppsLauncherModel(widgetPeeks: [], apps: [])
        }
        let apps = manager.apps.filter { bot == nil || $0.botUserId == bot }
        let appIds = Set(apps.map(\.id))
        let available = apps.filter { manager.hasPage($0.id) }.map { (id: $0.id, updatedAt: $0.updatedAt) }
        var widgets: [RelayAppsRecentsState.Widget] = []
        // The tab's order first (what the person placed), then the rest of the apps' widgets.
        for item in manager.layout.items {
            if case let .widget(app, widget, _) = item, appIds.contains(app) {
                widgets.append(RelayAppsRecentsState.Widget(app: app, widget: widget))
            }
        }
        for app in apps {
            for spec in manager.layout.widgets(app.id) {
                let widget = RelayAppsRecentsState.Widget(app: app.id, widget: spec.id)
                if !widgets.contains(widget) {
                    widgets.append(widget)
                }
            }
        }
        return RelayAppsLauncherModel.make(recents: self.state, available: available, widgets: widgets)
    }

    private func save() {
        if let manager = self.manager {
            let widgets = Set(manager.apps.flatMap { app in manager.layout.widgets(app.id).map { RelayAppsRecentsState.Widget(app: app.id, widget: $0.id) } })
            // Only once the list is known (a pull or the cache): an empty list at launch would wipe the recents.
            if !manager.apps.isEmpty {
                self.state.prune(apps: Set(manager.apps.map(\.id)), widgets: widgets)
            }
        }
        if let data = try? JSONEncoder().encode(self.state) {
            try? data.write(to: self.file, options: .atomic)
        }
    }

    #if DEBUG
    public func debugState() -> [String: Any] {
        return ["apps": self.state.apps, "widgets": self.state.widgets.map { "\($0.app)/\($0.widget)" }]
    }
    #endif
}

/// An app's icon as an image (the launcher menu's rows): its emoji or initial on its colour, rounded like the tab's.
public enum RelayAppIcon {
    @MainActor
    public static func image(_ app: RelayAppSummary, size: CGFloat) -> UIImage {
        let color = RelayAppCell.color(app.color, fallbackSeed: app.id)
        let text = (app.icon?.isEmpty == false ? app.icon : nil) ?? String(app.name.prefix(1)).uppercased()
        let bounds = CGRect(x: 0.0, y: 0.0, width: size, height: size)
        return UIGraphicsImageRenderer(bounds: bounds).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: size * 0.27).fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size * 0.55, weight: .semibold), .foregroundColor: UIColor.white]
            let string = NSAttributedString(string: text, attributes: attributes)
            let textSize = string.size()
            string.draw(at: CGPoint(x: (size - textSize.width) / 2.0, y: (size - textSize.height) / 2.0))
        }
    }
}
