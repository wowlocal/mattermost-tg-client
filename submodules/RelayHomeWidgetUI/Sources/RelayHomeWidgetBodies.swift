import SwiftUI
import WidgetKit
import RelayHomeWidgetKit

/// The body of a card per template and family (docs/relay-home-widgets.md, D2's table).
@available(iOS 17.0, *)
struct RelayHomeBody: View {
    let content: RelayHomeContent
    let key: String
    let tone: Color
    let accented: Bool
    let buttons: RelayHomeButtons
    let now: Date

    @Environment(\.relayHomeFamily) private var family

    private var large: Bool {
        return self.family == .systemLarge || self.family == .systemExtraLarge
    }

    private var small: Bool {
        return self.family == .systemSmall
    }

    var body: some View {
        switch self.content.body {
        case .titleOnly, .picture:
            Text(self.content.title)
                .font(.system(size: 20, weight: .semibold))
                .lineLimit(3)
                .minimumScaleFactor(0.7)
        case let .stat(value, unit, tight, caption, delta, trend, spark):
            self.stat(value: value, unit: unit, tight: tight, caption: caption, delta: delta, trend: trend, spark: spark)
        case let .progress(steps, current, percent, eta, caption):
            self.progress(steps: steps, current: current, percent: percent, eta: eta, caption: caption)
        case let .list(rows):
            self.list(rows: rows)
        case let .chart(kind, points, labels, value, unit, caption):
            self.chart(kind: kind, points: points, labels: labels, value: value, unit: unit, caption: caption)
        case let .note(lines, when, caption):
            self.note(lines: lines, when: when, caption: caption)
        case let .scoreboard(sides, caption, serving, step):
            self.scoreboard(sides: sides, caption: caption, serving: serving, step: step)
        }
    }

    // MARK: stat

    @ViewBuilder
    private func statValue(value: String, unit: String?, tight: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: tight ? 0 : 4) {
            Text(value)
                .font(.system(size: self.small ? 34 : 40, weight: .semibold, design: .rounded))
                .widgetAccentable()
            if let unit {
                Text(unit)
                    .font(.system(size: self.small ? 17 : 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    @ViewBuilder
    private func statSub(caption: String?, delta: String?, trend: String?) -> some View {
        if delta != nil || caption != nil {
            HStack(spacing: 4) {
                if let delta {
                    Text((trend == "up" ? "▲ " : trend == "down" ? "▼ " : "") + delta)
                        .foregroundStyle(trend == "down" ? AnyShapeStyle(RelayHomePalette.tone(.bad, accented: self.accented)) : trend == "up" ? AnyShapeStyle(RelayHomePalette.tone(.ok, accented: self.accented)) : AnyShapeStyle(.secondary))
                }
                if let caption {
                    Text(caption)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13, weight: .medium))
            .lineLimit(self.small ? 2 : 1)
        }
    }

    @ViewBuilder
    private func stat(value: String, unit: String?, tight: Bool, caption: String?, delta: String?, trend: String?, spark: [Double]) -> some View {
        if self.small || spark.count < 2 {
            VStack(alignment: .leading, spacing: 2) {
                self.statValue(value: value, unit: unit, tight: tight)
                self.statSub(caption: caption, delta: delta, trend: trend)
            }
        } else if self.large {
            VStack(alignment: .leading, spacing: 8) {
                self.statValue(value: value, unit: unit, tight: tight)
                self.statSub(caption: caption, delta: delta, trend: trend)
                RelayHomeLineChart(points: spark, tone: self.tone, filled: true)
                    .frame(maxHeight: .infinity)
            }
        } else {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    self.statValue(value: value, unit: unit, tight: tight)
                    self.statSub(caption: caption, delta: delta, trend: trend)
                }
                RelayHomeLineChart(points: spark, tone: self.tone, filled: true)
                    .frame(maxWidth: .infinity, maxHeight: 56)
            }
        }
    }

    // MARK: progress

    @ViewBuilder
    private func progress(steps: [String], current: Int?, percent: Double?, eta: String?, caption: String?) -> some View {
        let label = current.map { steps[$0] } ?? eta ?? ""
        let percentText = percent.map { "\(Int($0.rounded()))%" }
        if self.small {
            HStack(alignment: .center, spacing: 10) {
                if let percent {
                    RelayHomeRing(fraction: percent / 100.0, tone: self.tone, lineWidth: 6)
                        .frame(width: 44, height: 44)
                }
                VStack(alignment: .leading, spacing: 2) {
                    // rc-4: one word stays on one line and scales (the iPad's small widget broke «Отправлена» into
                    // «Отправлен / а»: SwiftUI wraps mid-word before it scales); a phrase may take two lines.
                    let shown = label.isEmpty ? (percentText ?? "") : label
                    Text(shown)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(shown.contains(" ") ? 2 : 1)
                        .minimumScaleFactor(0.6)
                        .widgetAccentable()
                    if let percentText, !label.isEmpty {
                        Text(percentText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(label)
                        .font(.system(size: 22, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .widgetAccentable()
                    Spacer(minLength: 4)
                    if let percentText {
                        Text(percentText)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
                if steps.count > 1 {
                    RelayHomeSegments(count: steps.count, current: current ?? -1, tone: self.tone)
                        .frame(height: 6)
                } else if let percent {
                    RelayHomeBar(fraction: percent / 100.0, tone: self.tone)
                        .frame(height: 6)
                }
                if self.large && steps.count > 1 {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                            HStack(spacing: 8) {
                                Image(systemName: index < (current ?? -1) ? "checkmark.circle.fill" : index == current ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(index <= (current ?? -1) ? AnyShapeStyle(self.tone) : AnyShapeStyle(.tertiary))
                                    .font(.system(size: 14))
                                Text(step)
                                    .font(.system(size: 15, weight: index == current ? .semibold : .regular))
                                    .foregroundStyle(index <= (current ?? -1) ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.top, 4)
                } else if steps.count > 1 {
                    HStack {
                        Text(steps.first ?? "")
                        Spacer(minLength: 4)
                        Text(steps.last ?? "")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                if let line = [eta.flatMap { current != nil ? $0 : nil }, caption].compactMap({ $0 }).first {
                    Text(line)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: list

    @ViewBuilder
    private func list(rows: [RelayHomeContent.Row]) -> some View {
        let limit = self.small ? 3 : self.large ? 8 : 6
        let shown = Array(rows.prefix(limit))
        if self.family == .systemMedium && shown.count > 3 {
            HStack(alignment: .top, spacing: 12) {
                self.rowsColumn(Array(shown.prefix(3)))
                self.rowsColumn(Array(shown.dropFirst(3)))
            }
        } else {
            self.rowsColumn(shown)
        }
    }

    private func rowsColumn(_ rows: [RelayHomeContent.Row]) -> some View {
        VStack(alignment: .leading, spacing: self.large ? 8 : 5) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 6) {
                    if let state = row.state {
                        Circle()
                            .fill(RelayHomePalette.tone(state, accented: self.accented))
                            .frame(width: 7, height: 7)
                            .widgetAccentable()
                    }
                    Text(row.label)
                        .font(.system(size: 14))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let value = row.value {
                        Text(value)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: chart

    @ViewBuilder
    private func chart(kind: String, points: [Double], labels: [String], value: String?, unit: String?, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let value {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value)
                        .font(.system(size: self.small ? 26 : 30, weight: .semibold, design: .rounded))
                        .widgetAccentable()
                    if let unit {
                        Text(unit)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    if !self.small, let caption {
                        Spacer(minLength: 4)
                        Text(caption)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            }
            if points.count >= 2 {
                Group {
                    if kind == "bars" {
                        RelayHomeBars(points: points, tone: self.tone)
                    } else {
                        RelayHomeLineChart(points: points, tone: self.tone, filled: true)
                    }
                }
                .frame(maxHeight: .infinity)
                if self.large, !labels.isEmpty {
                    HStack {
                        Text(labels.first ?? "")
                        Spacer(minLength: 4)
                        if labels.count > 2 {
                            Text(labels[labels.count / 2])
                            Spacer(minLength: 4)
                        }
                        Text(labels.last ?? "")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
    }

    // MARK: note

    @ViewBuilder
    private func note(lines: [String], when: Date?, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let when {
                RelayHomeWhen(when: when, now: self.now, tone: self.tone)
            }
            Text(lines.joined(separator: "\n"))
                .font(.system(size: self.small ? 13 : 14))
                .lineLimit(self.small ? (when == nil ? 5 : 4) : self.large ? 16 : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            if self.large, let caption {
                Text(caption)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: scoreboard

    @ViewBuilder
    private func scoreboard(sides: [RelayHomeContent.Side], caption: String?, serving: Int?, step: Int) -> some View {
        if self.small {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<2, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline) {
                        Text(sides[index].name)
                            .font(.system(size: 15, weight: serving == index ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(sides[index].score)")
                            .relayHomeScoreTransition()
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .widgetAccentable()
                    }
                }
            }
        } else {
            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(0..<2, id: \.self) { index in
                        VStack(spacing: 6) {
                            HStack(spacing: 4) {
                                if serving == index {
                                    Circle().fill(self.tone).frame(width: 6, height: 6).widgetAccentable()
                                }
                                Text(sides[index].name)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text("\(sides[index].score)")
                                .relayHomeScoreTransition()
                                .font(.system(size: self.large ? 64 : 40, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .widgetAccentable()
                            HStack(spacing: 6) {
                                self.buttons.score(self.key, index, -step, sides[index].name)
                                self.buttons.score(self.key, index, step, sides[index].name)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                if self.large, let caption {
                    Text(caption)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Small drawing pieces

/// «через 21 мин», «в 14:30», «завтра в 14:30» (Telegram's way, minutes only; the timeline moves it each minute).
@available(iOS 17.0, *)
struct RelayHomeWhen: View {
    let when: Date
    let now: Date
    let tone: Color
    @Environment(\.relayHomeLang) private var lang

    var body: some View {
        Text(RelayHomeWhenText.text(when: self.when, now: self.now, lang: self.lang))
        .minimumScaleFactor(0.85)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(self.when > self.now ? AnyShapeStyle(self.tone) : AnyShapeStyle(.secondary))
        .lineLimit(1)
        .widgetAccentable()
    }
}

@available(iOS 17.0, *)
struct RelayHomeRing: View {
    let fraction: Double
    let tone: Color
    let lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.2), lineWidth: self.lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1.0, self.fraction)))
                .stroke(self.tone, style: StrokeStyle(lineWidth: self.lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .widgetAccentable()
        }
    }
}

@available(iOS 17.0, *)
struct RelayHomeBar: View {
    let fraction: Double
    let tone: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(self.tone)
                    .frame(width: geometry.size.width * max(0.0, min(1.0, self.fraction)))
                    .widgetAccentable()
            }
        }
    }
}

@available(iOS 17.0, *)
struct RelayHomeSegments: View {
    let count: Int
    let current: Int
    let tone: Color

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<self.count, id: \.self) { index in
                Capsule()
                    .fill(index <= self.current ? AnyShapeStyle(self.tone) : AnyShapeStyle(Color.secondary.opacity(0.2)))
            }
        }
        .widgetAccentable()
    }
}

@available(iOS 17.0, *)
struct RelayHomeLineChart: View {
    let points: [Double]
    let tone: Color
    let filled: Bool

    private func normalized() -> [Double] {
        guard let low = self.points.min(), let high = self.points.max() else {
            return []
        }
        return self.points.map { high == low ? 0.5 : ($0 / 2.0 - low / 2.0) / (high / 2.0 - low / 2.0) }
    }

    var body: some View {
        GeometryReader { geometry in
            let values = self.normalized()
            let width = geometry.size.width
            let height = geometry.size.height
            let step = values.count > 1 ? width / CGFloat(values.count - 1) : 0
            let line = Path { path in
                for (index, value) in values.enumerated() {
                    let point = CGPoint(x: CGFloat(index) * step, y: height - CGFloat(value) * (height - 4) - 2)
                    if index == 0 {
                        path.move(to: point)
                    } else {
                        path.addLine(to: point)
                    }
                }
            }
            ZStack {
                if self.filled {
                    Path { path in
                        path.addPath(line)
                        path.addLine(to: CGPoint(x: width, y: height))
                        path.addLine(to: CGPoint(x: 0, y: height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [self.tone.opacity(0.25), self.tone.opacity(0.0)], startPoint: .top, endPoint: .bottom))
                }
                line.stroke(self.tone, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .widgetAccentable()
            }
        }
        .accessibilityHidden(true)
    }
}

@available(iOS 17.0, *)
struct RelayHomeBars: View {
    let points: [Double]
    let tone: Color

    var body: some View {
        GeometryReader { geometry in
            let top = max(self.points.max() ?? 1.0, 0.000_001)
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(self.points.enumerated()), id: \.offset) { _, value in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(self.tone)
                        .frame(height: max(2, geometry.size.height * CGFloat(max(0.0, value) / top)))
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .widgetAccentable()
        }
        .accessibilityHidden(true)
    }
}

@available(iOS 17.0, *)
extension View {
    /// A score changes without an animation (HOME-014). SpringBoard keeps showing the widget's last render once the
    /// live view goes, and after a burst of taps that render was a frame from inside the score's transition: the
    /// previous digit half-rolled («2» with the «3» coming in) stayed on the Home Screen for minutes while the data
    /// said 3. The default transition (a cross-fade) froze the same way (a ghosted digit, rc-2).
    func relayHomeScoreTransition() -> some View {
        return self
            .contentTransition(.identity)
            .transaction { transaction in
                transaction.animation = nil
            }
    }
}
