import SwiftUI
import WidgetKit
import RelayHomeWidgetKit

/// Telegram's widget palette (Telegram/WidgetKitWidget: white / #1C1C1E background, the «Updated at» footer in 12 pt
/// secondary) and iOS's system tones.
@available(iOS 17.0, *)
public enum RelayHomePalette {
    public static func background(_ scheme: ColorScheme) -> Color {
        return scheme == .dark ? Color(.sRGB, red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0, opacity: 1.0) : .white
    }

    /// The footer band under a card (Telegram's chats widget): #F2F2F7 light, #151515 dark.
    public static func footer(_ scheme: ColorScheme) -> Color {
        return scheme == .dark ? Color(.sRGB, red: 21.0 / 255.0, green: 21.0 / 255.0, blue: 21.0 / 255.0, opacity: 1.0) : Color(.sRGB, red: 242.0 / 255.0, green: 242.0 / 255.0, blue: 247.0 / 255.0, opacity: 1.0)
    }

    public static let accent = Color(.sRGB, red: 0.0, green: 122.0 / 255.0, blue: 1.0, opacity: 1.0)
    static let ok = Color(.sRGB, red: 52.0 / 255.0, green: 199.0 / 255.0, blue: 89.0 / 255.0, opacity: 1.0)
    static let warn = Color(.sRGB, red: 1.0, green: 149.0 / 255.0, blue: 0.0, opacity: 1.0)
    static let bad = Color(.sRGB, red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0, opacity: 1.0)

    static func tone(_ tone: RelayHomeContent.Tone, accented: Bool) -> Color {
        if accented {
            return .primary
        }
        switch tone {
        case .neutral, .info:
            return self.accent
        case .ok:
            return self.ok
        case .warn:
            return self.warn
        case .bad:
            return self.bad
        }
    }
}

/// The buttons a widget may show (D6). The extension passes App Intent buttons; the app's preview passes inert views.
@available(iOS 17.0, *)
public struct RelayHomeButtons {
    public var refresh: (_ key: String, _ live: Bool) -> AnyView
    public var score: (_ key: String, _ side: Int, _ delta: Int, _ label: String) -> AnyView
    /// A list card's row action (a toggle or a counter), or its undo.
    public var row: (_ key: String, _ op: RelayHomeRowOp, _ title: String?, _ undo: Bool, _ label: String) -> AnyView

    public init(refresh: @escaping (_ key: String, _ live: Bool) -> AnyView, score: @escaping (_ key: String, _ side: Int, _ delta: Int, _ label: String) -> AnyView, row: @escaping (_ key: String, _ op: RelayHomeRowOp, _ title: String?, _ undo: Bool, _ label: String) -> AnyView = RelayHomeButtons.inertRow) {
        self.refresh = refresh
        self.score = score
        self.row = row
    }

    public static let inertRow: (_ key: String, _ op: RelayHomeRowOp, _ title: String?, _ undo: Bool, _ label: String) -> AnyView = { _, _, title, undo, _ in
        AnyView(RelayHomeRowActionGlyph(title: title, undo: undo, on: false))
    }

    /// The preview's: the same glyphs, no action.
    public static let inert = RelayHomeButtons(refresh: { _, _ in
        AnyView(RelayHomeRefreshGlyph())
    }, score: { _, _, delta, _ in
        AnyView(RelayHomeScoreGlyph(delta: delta))
    })
}

/// What one widget shows (the extension's timeline entry, or the app's preview).
@available(iOS 17.0, *)
public enum RelayHomeWidgetState: Equatable {
    /// No card exists yet: «Попросите бота сделать виджет».
    case unconfigured
    /// Cards exist, none chosen: «Удерживайте виджет → «Изменить виджет»».
    case choose
    /// The app has not written a catalog this extension can read (no App Group yet, never opened).
    case openRelay
    /// Relay's passcode is on.
    case locked
    /// The chosen source's account is signed out.
    case signedOut
    /// The chosen source is gone (removed, expired, re-posted).
    case removed
    /// A card or picture.
    case item(RelayHomeItem, picture: RelayHomePicture)
}

@available(iOS 17.0, *)
public struct RelayHomeWidgetView: View {
    let state: RelayHomeWidgetState
    let lang: String
    let lockDetails: Bool
    let now: Date
    let buttons: RelayHomeButtons

    @Environment(\.relayHomeFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    public init(state: RelayHomeWidgetState, lang: String, lockDetails: Bool, now: Date, buttons: RelayHomeButtons) {
        self.state = state
        self.lang = lang
        self.lockDetails = lockDetails
        self.now = now
        self.buttons = buttons
    }

    private var strings: RelayHomeStrings {
        return RelayHomeStrings(lang: self.lang)
    }

    private var accented: Bool {
        return self.renderingMode != .fullColor
    }

    public var body: some View {
        Group {
            switch self.state {
            case .unconfigured:
                RelayHomeMessageView(glyph: "square.grid.2x2", title: self.strings.askBot, subtitle: nil)
            case .choose:
                RelayHomeMessageView(glyph: "hand.tap", title: self.strings.choose, subtitle: nil)
            case .openRelay:
                RelayHomeMessageView(glyph: "arrow.up.forward.app", title: self.strings.openRelay, subtitle: nil)
            case .locked:
                RelayHomeMessageView(glyph: "lock.fill", title: self.strings.locked, subtitle: nil)
            case .signedOut:
                RelayHomeMessageView(glyph: "person.crop.circle.badge.xmark", title: self.strings.signedOut, subtitle: nil)
            case .removed:
                RelayHomeMessageView(glyph: "trash", title: self.strings.removed, subtitle: self.strings.longPressToEdit)
            case let .item(item, picture):
                if item.template == "list", item.kind != .app, let rows = RelayHomeRows.parse(item.fields) {
                    RelayHomeRowsView(item: item, rows: rows, buttons: self.buttons, now: self.now)
                } else if item.kind == .app || item.template == "snapshot" {
                    RelayHomePictureView(item: item, picture: (self.colorScheme == .dark ? picture.dark : picture.light) ?? picture.light ?? picture.dark, pictureTime: picture.takenAt, lang: self.lang, now: self.now)
                } else {
                    RelayHomeCardView(item: item, content: RelayHomeContent.make(item), stamp: RelayHomeStamp.make(item: item, now: self.now, lang: self.lang), redact: !self.lockDetails, buttons: self.buttons, now: self.now)
                }
            }
        }
        .environment(\.relayHomeLang, self.lang)
        .containerBackground(for: .widget) {
            if self.accented {
                Color.clear
            } else {
                RelayHomePalette.background(self.colorScheme)
            }
        }
    }
}

// MARK: - States without data

@available(iOS 17.0, *)
struct RelayHomeMessageView: View {
    let glyph: String
    let title: String
    let subtitle: String?

    @Environment(\.relayHomeMargins) private var margins

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: self.glyph)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(RelayHomePalette.accent)
                .widgetAccentable()
            Spacer(minLength: 0)
            Text(self.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
            if let subtitle = self.subtitle {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(self.margins)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Pictures (Apps widgets and `snapshot` cards)

@available(iOS 17.0, *)
struct RelayHomePictureView: View {
    let item: RelayHomeItem
    let picture: URL?
    let pictureTime: Int64?
    let lang: String
    let now: Date

    @Environment(\.relayHomeMargins) private var margins

    var body: some View {
        if let picture, let image = UIImage(contentsOfFile: picture.path) {
            RelayHomePictureImage(image: image)
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if let stamp = RelayHomeStamp.make(item: self.item, pictureTime: self.pictureTime, now: self.now, lang: self.lang), stamp.stale {
                        Image(systemName: "clock.badge.exclamationmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(RelayHomePalette.warn)
                            .padding(6)
                            .accessibilityLabel(stamp.text)
                    }
                }
                .accessibilityLabel(self.item.title)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(self.item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(RelayHomeStrings(lang: self.lang).noPicture)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(self.margins)
        }
    }
}

/// The picture, desaturated in the tinted and clear Home Screen modes (iOS 18+; earlier systems tint nothing).
@available(iOS 17.0, *)
struct RelayHomePictureImage: View {
    let image: UIImage

    var body: some View {
        if #available(iOS 18.0, *) {
            Image(uiImage: self.image)
                .resizable()
                .widgetAccentedRenderingMode(.accentedDesaturated)
        } else {
            Image(uiImage: self.image)
                .resizable()
        }
    }
}

// MARK: - Cards

@available(iOS 17.0, *)
struct RelayHomeCardView: View {
    let item: RelayHomeItem
    let content: RelayHomeContent
    let stamp: RelayHomeStamp?
    let redact: Bool
    let buttons: RelayHomeButtons
    let now: Date

    @Environment(\.relayHomeFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.relayHomeMargins) private var margins

    private var accented: Bool {
        return self.renderingMode != .fullColor
    }

    private var toneColor: Color {
        return RelayHomePalette.tone(self.content.tone, accented: self.accented)
    }

    private var showsButtons: Bool {
        return self.family == .systemMedium || self.family == .systemLarge || self.family == .systemExtraLarge
    }

    /// A large card whose body reads top-down (progress, note, list) starts it under the title; the others (a big
    /// scoreboard, a stat, a title only) stay centred, as before (rc-3 review of HOME-013).
    private var isLarge: Bool {
        guard self.family == .systemLarge || self.family == .systemExtraLarge else {
            return false
        }
        return ["progress", "note", "list"].contains(self.item.template ?? "")
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                RelayHomeHeader(title: self.content.title, visual: self.content.visual, tone: self.toneColor, accented: self.accented)
                if self.isLarge {
                    // A large card's body starts right under the title, as in Apple's and Telegram's widgets, and the
                    // spare room goes to the bottom (HOME-013: centred, it floated ~80–130 pt below the title).
                    Color.clear
                        .frame(height: 8)
                } else {
                    Spacer(minLength: 4)
                }
                RelayHomeBody(content: self.content, key: self.item.key, tone: self.toneColor, accented: self.accented, buttons: self.buttons, now: self.now)
                    .privacySensitive(self.redact)
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(EdgeInsets(top: self.margins.top, leading: self.margins.leading, bottom: 0, trailing: self.margins.trailing))
            // Telegram's widget footer (D11; rc-2 UX HOME-003): a full-width 22 pt band under the card, «Updated at …»
            // in 12 pt secondary on #F2F2F7 / #151515 (the system drops the band's fill in tinted and clear modes).
            RelayHomeFooter(stamp: self.stamp, key: self.item.key, live: self.item.live, showsRefresh: self.showsButtons, buttons: self.buttons)
                .padding(.horizontal, self.margins.leading)
                .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
                .background(self.accented ? Color.clear : RelayHomePalette.footer(self.colorScheme))
        }
        .accessibilityElement(children: self.content.isScoreboard ? .contain : .combine)
        .accessibilityIdentifier("relay-home-widget-" + (self.item.template ?? "title"))
    }
}

extension RelayHomeContent {
    /// A scoreboard keeps its ± buttons as separate VoiceOver elements; every other card reads as one (D11).
    var isScoreboard: Bool {
        if case .scoreboard = self.body {
            return true
        }
        return false
    }
}

@available(iOS 17.0, *)
struct RelayHomeHeader: View {
    let title: String
    let visual: RelayHomeContent.Visual?
    let tone: Color
    let accented: Bool

    var body: some View {
        HStack(spacing: 6) {
            if let visual = self.visual {
                RelayHomeVisualChip(visual: visual, tone: self.tone, accented: self.accented)
            }
            Text(self.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

@available(iOS 17.0, *)
struct RelayHomeVisualChip: View {
    let visual: RelayHomeContent.Visual
    let tone: Color
    let accented: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(self.tone.opacity(self.accented ? 0.25 : 0.15))
            switch self.visual {
            case let .icon(emoji):
                Text(emoji)
                    .font(.system(size: 12))
            case let .chart(kind):
                Image(systemName: kind == "ring" ? "circle.dashed" : kind == "bars" ? "chart.bar.fill" : "chart.xyaxis.line")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(self.tone)
            }
        }
        .frame(width: 20, height: 20)
        .widgetAccentable()
        .accessibilityHidden(true)
    }
}

@available(iOS 17.0, *)
struct RelayHomeFooter: View {
    let stamp: RelayHomeStamp?
    let key: String
    let live: Bool
    let showsRefresh: Bool
    let buttons: RelayHomeButtons

    var body: some View {
        HStack(spacing: 4) {
            if let stamp = self.stamp {
                Text(stamp.text)
                    .font(.system(size: 12))
                    .foregroundStyle(stamp.stale ? AnyShapeStyle(RelayHomePalette.warn) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            // A phone-run (live) card has no ↻ in v1: the app runs no live sources for home cards yet (review fix 12).
            if self.showsRefresh && !self.live {
                self.buttons.refresh(self.key, self.live)
            }
        }
    }
}

/// The ↻ glyph (also the preview's inert button).
@available(iOS 17.0, *)
public struct RelayHomeRefreshGlyph: View {
    public init() {
    }

    public var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 20)
            .contentShape(Rectangle())
    }
}

/// The scoreboard's − / + glyph.
@available(iOS 17.0, *)
public struct RelayHomeScoreGlyph: View {
    let delta: Int

    public init(delta: Int) {
        self.delta = delta
    }

    public var body: some View {
        Image(systemName: self.delta > 0 ? "plus" : "minus")
            .font(.system(size: 15, weight: .bold))
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .contentShape(Capsule())
    }
}

// MARK: - Layout environment

/// The family and margins the views lay out for. WidgetKit's own values are read-only, so the extension copies them in
/// (`RelayHomeLayoutReader`) and the app's preview sets them for the size it shows.
@available(iOS 17.0, *)
private struct RelayHomeFamilyKey: EnvironmentKey {
    static let defaultValue: WidgetFamily = .systemSmall
}

@available(iOS 17.0, *)
private struct RelayHomeLangKey: EnvironmentKey {
    static let defaultValue = "en"
}

@available(iOS 17.0, *)
private struct RelayHomeMarginsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
}

@available(iOS 17.0, *)
public extension EnvironmentValues {
    var relayHomeFamily: WidgetFamily {
        get { self[RelayHomeFamilyKey.self] }
        set { self[RelayHomeFamilyKey.self] = newValue }
    }

    var relayHomeMargins: EdgeInsets {
        get { self[RelayHomeMarginsKey.self] }
        set { self[RelayHomeMarginsKey.self] = newValue }
    }

    /// The widget's language («ru» / «en»), for words drawn inside the cards.
    var relayHomeLang: String {
        get { self[RelayHomeLangKey.self] }
        set { self[RelayHomeLangKey.self] = newValue }
    }
}

/// In the extension: WidgetKit's family and content margins into the views' environment.
@available(iOS 17.0, *)
public struct RelayHomeLayoutReader<Content: View>: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins
    let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        self.content
            .environment(\.relayHomeFamily, self.family)
            .environment(\.relayHomeMargins, self.margins)
    }
}

// MARK: - Lock Screen (accessory families)

/// The Lock Screen widget (D2's accessory column): inline «📦 Посылка: В пути · 67%», a circular gauge or the visual
/// with the short value, a rectangular title + value + stamp. Values are `.privacySensitive()`: the system hides them
/// while locked only when the person turned Lock Screen widgets off under «Allow Access When Locked» (review 1).
@available(iOS 17.0, *)
public struct RelayHomeAccessoryView: View {
    let state: RelayHomeWidgetState
    let lang: String
    let now: Date

    @Environment(\.relayHomeFamily) private var family

    public init(state: RelayHomeWidgetState, lang: String, now: Date) {
        self.state = state
        self.lang = lang
        self.now = now
    }

    private var strings: RelayHomeStrings {
        return RelayHomeStrings(lang: self.lang)
    }

    private var message: String? {
        switch self.state {
        case .unconfigured:
            return self.strings.askBot
        case .choose:
            return self.strings.chooseLock
        case .openRelay:
            return self.strings.openRelay
        case .locked:
            return self.strings.locked
        case .signedOut:
            return self.strings.signedOut
        case .removed:
            return self.strings.removed
        case .item:
            return nil
        }
    }

    public var body: some View {
        if case let .item(item, _) = self.state {
            self.itemView(item: item, content: RelayHomeContent.make(item))
                .containerBackground(for: .widget) {
                    Color.clear
                }
        } else {
            Group {
                switch self.family {
                case .accessoryInline:
                    Text(self.message ?? "")
                case .accessoryCircular:
                    ZStack {
                        AccessoryWidgetBackground()
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 20, weight: .medium))
                    }
                default:
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Relay")
                            .font(.headline)
                        Text(self.message ?? "")
                            .font(.caption)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .containerBackground(for: .widget) {
                Color.clear
            }
        }
    }

    private func emoji(_ content: RelayHomeContent) -> String? {
        if case let .icon(emoji)? = content.visual {
            return emoji
        }
        return nil
    }

    @ViewBuilder
    private func itemView(item: RelayHomeItem, content: RelayHomeContent) -> some View {
        let line = content.line
        switch self.family {
        case .accessoryInline:
            Text([self.emoji(content), content.title + (line.isEmpty ? "" : ": " + line)].compactMap { $0 }.joined(separator: " "))
                .privacySensitive()
        case .accessoryCircular:
            if let fraction = content.fraction {
                Gauge(value: fraction) {
                    Text(self.emoji(content) ?? "")
                } currentValueLabel: {
                    Text("\(Int((fraction * 100).rounded()))")
                        .privacySensitive()
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        if let emoji = self.emoji(content) {
                            Text(emoji)
                                .font(.system(size: 14))
                        }
                        Text(self.circularValue(content))
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                            .privacySensitive()
                    }
                    .padding(4)
                }
            }
        default:
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let emoji = self.emoji(content) {
                        Text(emoji)
                    }
                    Text(content.title)
                        .lineLimit(1)
                }
                .font(.headline)
                .widgetAccentable()
                Text(line.isEmpty ? " " : line)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .privacySensitive()
                if let stamp = RelayHomeStamp.make(item: item, now: self.now, lang: self.lang) {
                    Text(stamp.text)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A short value for the round widget: a stat's value, a score «7:5», else the line's start.
    private func circularValue(_ content: RelayHomeContent) -> String {
        switch content.body {
        case let .stat(value, unit, tight, _, _, _, _):
            if let unit, tight {
                return value + unit
            }
            return value
        case let .scoreboard(sides, _, _, _):
            return "\(sides[0].score):\(sides[1].score)"
        default:
            return String(content.line.prefix(6))
        }
    }
}

// MARK: - The app's preview

/// The widget as the add sheet shows it: the same views at a family's size, with the Home Screen's rounded corners and
/// Telegram's widget background (WidgetKit draws neither outside a widget).
@available(iOS 17.0, *)
public struct RelayHomePreview: View {
    let state: RelayHomeWidgetState
    let lang: String
    let family: WidgetFamily
    let size: CGSize
    let now: Date

    @Environment(\.colorScheme) private var colorScheme

    public init(state: RelayHomeWidgetState, lang: String, family: WidgetFamily, size: CGSize, now: Date = Date()) {
        self.state = state
        self.lang = lang
        self.family = family
        self.size = size
        self.now = now
    }

    public var body: some View {
        RelayHomeWidgetView(state: self.state, lang: self.lang, lockDetails: true, now: self.now, buttons: .inert)
            .environment(\.relayHomeFamily, self.family)
            .environment(\.relayHomeMargins, EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
            .frame(width: self.size.width, height: self.size.height)
            .background(RelayHomePalette.background(self.colorScheme))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 2)
    }
}
