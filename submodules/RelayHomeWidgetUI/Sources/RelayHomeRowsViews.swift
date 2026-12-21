import SwiftUI
import WidgetKit
import RelayHomeWidgetKit

// Home Screen list bindings (docs/relay-location-widgets.md): a home `list` card whose rows the phone orders and
// filters (by distance from the phone, by the rows' state), with the walk to each when asked, one action per row (a
// toggle or a counter, with an undo) and each row's own link.

/// What the extension knows when it draws (the app's preview has none): the location and the last row op's undo.
public struct RelayHomeDeviceContext: Equatable {
    public var access: RelayHomeLocationAccess
    public var fix: RelayHomeLocationFix?
    /// The last row op of this card while it can be undone.
    public var undo: RelayHomeRowUndo.Entry?

    public init(access: RelayHomeLocationAccess, fix: RelayHomeLocationFix?, undo: RelayHomeRowUndo.Entry? = nil) {
        self.access = access
        self.fix = fix
        self.undo = undo
    }
}

@available(iOS 17.0, *)
private struct RelayHomeDeviceContextKey: EnvironmentKey {
    static let defaultValue: RelayHomeDeviceContext? = nil
}

@available(iOS 17.0, *)
public extension EnvironmentValues {
    /// nil: the app's preview (rows in list order, no distances).
    var relayHomeDeviceContext: RelayHomeDeviceContext? {
        get { self[RelayHomeDeviceContextKey.self] }
        set { self[RelayHomeDeviceContextKey.self] = newValue }
    }
}

public struct RelayHomeRowsStrings {
    public let russian: Bool

    public init(lang: String) {
        self.russian = lang.lowercased().hasPrefix("ru")
    }

    public var undo: String { self.russian ? "Вернуть" : "Undo" }
    public var allHidden: String { self.russian ? "Всё отмечено" : "All done" }
    public var empty: String { self.russian ? "Пусто" : "Empty" }
    public var locating: String { self.russian ? "Определяем геопозицию…" : "Finding your location…" }
    public var allow: String { self.russian ? "Нажмите, чтобы разрешить геопозицию" : "Tap to allow location" }
    public var denied: String { self.russian ? "Геопозиция для Relay выключена · Нажмите, чтобы открыть настройки" : "Location is off for Relay · Tap to open Settings" }
    public var widgetDenied: String { self.russian ? "Разрешите геопозицию виджетам: Настройки → Relay → Геопозиция" : "Allow location for widgets: Settings → Relay → Location" }

    public func count(_ on: Int, of total: Int, label: String) -> String {
        return self.russian ? "\(label): \(on) из \(total)" : "\(label): \(on) of \(total)"
    }

    public func total(_ value: Int, label: String) -> String {
        return self.russian ? "Всего: \(value)" : "Total: \(value)"
    }

    public func walk(minutes: Int, meters: Double, lang: String) -> String {
        return RelayHomeWalk.minutesText(minutes, lang: lang) + " · " + RelayHomeWalk.distanceText(meters: meters, lang: lang)
    }

    public func fixAt(_ time: String) -> String {
        return self.russian ? "Геопозиция в \(time)" : "Location at \(time)"
    }

    public func actionLabel(_ row: String, _ action: String) -> String {
        return "\(row): \(action)"
    }

    public func undoLabel(_ row: String) -> String {
        return self.russian ? "Вернуть: \(row)" : "Undo: \(row)"
    }
}

/// A row action's glyph (the preview's inert button too): a capsule with the action's label, or a compact check.
@available(iOS 17.0, *)
public struct RelayHomeRowActionGlyph: View {
    let title: String?
    let undo: Bool
    let on: Bool

    public init(title: String?, undo: Bool, on: Bool) {
        self.title = title
        self.undo = undo
        self.on = on
    }

    public var body: some View {
        HStack(spacing: 4) {
            if self.undo {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .bold))
            } else if self.title == nil {
                Image(systemName: self.on ? "checkmark.circle.fill" : "checkmark")
                    .font(.system(size: 12, weight: .bold))
            }
            if let title = self.title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(self.undo ? AnyShapeStyle(.secondary) : AnyShapeStyle(RelayHomePalette.accent))
        .padding(.horizontal, self.title == nil ? 0 : 10)
        .frame(minWidth: 30, minHeight: 28)
        .background(Capsule().fill((self.undo ? Color.secondary : RelayHomePalette.accent).opacity(0.14)))
        .contentShape(Capsule())
        .widgetAccentable()
    }
}

@available(iOS 17.0, *)
struct RelayHomeRowsView: View {
    let item: RelayHomeItem
    let rows: RelayHomeRows
    let buttons: RelayHomeButtons
    let now: Date

    @Environment(\.relayHomeFamily) private var family
    @Environment(\.relayHomeMargins) private var margins
    @Environment(\.relayHomeLang) private var lang
    @Environment(\.relayHomeDeviceContext) private var context
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    private var strings: RelayHomeRowsStrings {
        return RelayHomeRowsStrings(lang: self.lang)
    }

    private var accented: Bool {
        return self.renderingMode != .fullColor
    }

    private var small: Bool {
        return self.family == .systemSmall
    }

    private var large: Bool {
        return self.family == .systemLarge || self.family == .systemExtraLarge
    }

    /// Location is needed and missing (not the preview's case).
    private var locationBlocked: RelayHomeLocationAccess? {
        guard self.rows.needsLocation, let context = self.context, context.access != .allowed else {
            return nil
        }
        return context.access
    }

    private var fix: RelayHomeLocationFix? {
        guard let context = self.context, context.access == .allowed else {
            return nil
        }
        return context.fix
    }

    /// How many rows the family has room for.
    private var cap: Int {
        return self.small ? 1 : self.large ? 6 : 2
    }

    var body: some View {
        let drawn = self.rows.drawn(from: self.fix, cap: self.cap)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                RelayHomeHeader(title: self.rows.title ?? self.item.title, visual: RelayHomeContent.make(self.item).visual, tone: self.accented ? .primary : RelayHomePalette.accent, accented: self.accented)
                Color.clear.frame(height: self.small ? 6 : 8)
                self.content(drawn)
                Spacer(minLength: 0)
                if !self.small, self.locationBlocked == nil, let undo = self.context?.undo, let row = self.rows.row(undo.row) {
                    HStack(spacing: 6) {
                        Text(row.label)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        self.buttons.row(self.item.key, RelayHomeRowOp.undo(row: row.id, stateKey: undo.key, before: undo.before), self.strings.undo, true, self.strings.undoLabel(row.label))
                    }
                    .accessibilityIdentifier("relay-home-row-undo")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(EdgeInsets(top: self.margins.top, leading: self.margins.leading, bottom: 4, trailing: self.margins.trailing))
            self.footer
                .padding(.horizontal, self.margins.leading)
                .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
                .background(self.accented ? Color.clear : RelayHomePalette.footer(self.colorScheme))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-home-widget-list-bound")
    }

    @ViewBuilder
    private func content(_ drawn: [RelayHomeDrawnRow]) -> some View {
        if let access = self.locationBlocked {
            Link(destination: RelayHomeLink.location(key: self.item.key)) {
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: "location.slash")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(RelayHomePalette.accent)
                        .widgetAccentable()
                    Text(access == .notAsked ? self.strings.allow : access == .widgetDenied ? self.strings.widgetDenied : self.strings.denied)
                        .font(.system(size: self.small ? 13 : 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(4)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("relay-home-location")
        } else if let first = drawn.first {
            VStack(alignment: .leading, spacing: self.small ? 4 : 6) {
                self.lead(first)
                let rest = Array(drawn.dropFirst())
                if !rest.isEmpty {
                    if self.large {
                        Divider().padding(.vertical, 2)
                    }
                    ForEach(rest, id: \.row.id) { entry in
                        self.compact(entry)
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                if self.rows.hiddenCount > 0 {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(RelayHomePalette.ok)
                        .widgetAccentable()
                }
                Text(self.rows.hiddenCount > 0 ? self.strings.allHidden : self.strings.empty)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
            }
        }
    }

    /// The measure under a row's label: the walk (and distance) when the card shows it, else the row's value.
    private func measure(_ entry: RelayHomeDrawnRow) -> String? {
        if self.rows.showWalk || self.rows.showDistance || self.rows.sortByDistance, let walk = entry.walk {
            if self.rows.showWalk || !self.rows.showDistance {
                return self.strings.walk(minutes: walk.minutes, meters: walk.meters, lang: self.lang)
            }
            return RelayHomeWalk.distanceText(meters: walk.meters, lang: self.lang)
        }
        return entry.row.value
    }

    private func actionButton(_ row: RelayHomeRow, compact: Bool) -> AnyView? {
        guard let action = self.rows.action else {
            return nil
        }
        let current = self.rows.value(row: row.id, key: action.key)
        let op = RelayHomeRowOp.tap(action, row: row.id, current: current)
        let on = current?.isOn ?? false
        var title: String?
        switch action.kind {
        case .toggle:
            title = compact ? nil : (on ? (action.onLabel ?? "✓ " + action.label) : action.label)
        case .counter:
            title = compact ? "\(current?.number ?? 0)" : "\(action.label) · \(current?.number ?? 0)"
        }
        return self.buttons.row(self.item.key, op, title, false, self.strings.actionLabel(row.label, action.label))
    }

    private func link(_ row: RelayHomeRow) -> URL {
        return row.link == nil ? RelayHomeLink.open(account: RelayHomeKey.account(of: self.item.key), key: self.item.key) : RelayHomeLink.row(key: self.item.key, row: row.id)
    }

    @ViewBuilder
    private func lead(_ entry: RelayHomeDrawnRow) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Link(destination: self.link(entry.row)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.row.label)
                        .font(.system(size: self.small ? 15 : 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    if let measure = self.measure(entry) {
                        HStack(spacing: 4) {
                            if entry.walk != nil {
                                Image(systemName: "figure.walk")
                                    .font(.system(size: self.small ? 12 : 13, weight: .semibold))
                            }
                            Text(measure)
                                .font(.system(size: self.small ? 14 : 15, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .foregroundStyle(self.accented ? AnyShapeStyle(.primary) : AnyShapeStyle(RelayHomePalette.accent))
                        .widgetAccentable()
                    } else if self.rows.needsLocation, self.context?.access == .allowed, self.fix == nil {
                        Text(self.strings.locating)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    if !self.small, let detail = entry.row.detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("relay-home-row-lead")
            if !self.small, let button = self.actionButton(entry.row, compact: false) {
                button
            }
        }
    }

    @ViewBuilder
    private func compact(_ entry: RelayHomeDrawnRow) -> some View {
        HStack(spacing: 8) {
            Link(destination: self.link(entry.row)) {
                HStack(spacing: 6) {
                    Text(entry.row.label)
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let walk = entry.walk, self.rows.needsLocation {
                        Text(RelayHomeWalk.minutesText(walk.minutes, lang: self.lang))
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let value = entry.row.value {
                        Text(value)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .accessibilityIdentifier("relay-home-row-\(entry.row.id)")
            if self.large, let button = self.actionButton(entry.row, compact: true) {
                button
            }
        }
    }

    /// The action's tally («Уже есть: 3 из 10», «Всего: 12»), or the caption; the time of an old fix on the right.
    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 6) {
            if let text = self.tally ?? self.rows.caption {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            if !self.small, let fix = self.fix, self.rows.needsLocation, Int64(self.now.timeIntervalSince1970 * 1000.0) - fix.at > 10 * 60 * 1000 {
                Text(self.strings.fixAt(Self.time(fix.at)))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var tally: String? {
        guard let action = self.rows.action else {
            return nil
        }
        switch action.kind {
        case .toggle:
            let on = self.rows.rows.filter { self.rows.value(row: $0.id, key: action.key)?.isOn ?? false }.count
            return self.strings.count(on, of: self.rows.rows.count, label: action.label)
        case .counter:
            let sum = self.rows.rows.reduce(0) { $0 + (self.rows.value(row: $1.id, key: action.key)?.number ?? 0) }
            return self.strings.total(sum, label: action.label)
        }
    }

    static func time(_ ms: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }
}
