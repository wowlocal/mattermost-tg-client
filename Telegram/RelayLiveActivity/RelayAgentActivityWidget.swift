import SwiftUI
import WidgetKit
import ActivityKit
import RelayLiveActivityKit

/// The lab's colours (docs/relay-browser-v2.md): purple for the agent, orange when it needs the person.
enum RelayActivityColors {
    static let purple = Color(red: 0x7B / 255.0, green: 0x61 / 255.0, blue: 0xFF / 255.0)
    static let orange = Color(red: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0)

    /// The state's accent: orange for a request, purple otherwise (green-free: done keeps the agent's colour).
    static func accent(_ content: RelayActivityContent) -> Color {
        return content.state == .needsYou ? orange : purple
    }
}

struct RelayAgentActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RelayAgentActivityAttributes.self) { context in
            RelayActivityLockScreenView(content: context.state, stale: context.isStale)
                .widgetURL(context.state.url)
        } dynamicIsland: { context in
            let content = context.state
            let stale = context.isStale
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RelayActivityAvatar(content: content, size: 44)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RelayActivityClock(content: content)
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 64, alignment: .trailing)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(content.headline(details: true))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(content.wantsPerson ? RelayActivityColors.accent(content) : .primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    RelayActivityExpandedBottom(content: content, stale: stale)
                }
            } compactLeading: {
                RelayActivityAvatar(content: content, size: 24)
            } compactTrailing: {
                RelayActivityCompactTrailing(content: content)
            } minimal: {
                Text(content.minimal)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(content.wantsPerson ? RelayActivityColors.accent(content) : .white)
            }
            .widgetURL(content.url)
            .keylineTint(RelayActivityColors.accent(content))
        }
    }
}

/// The bot's initial on the state's colour (no network images in an activity).
struct RelayActivityAvatar: View {
    let content: RelayActivityContent
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(RelayActivityColors.accent(content))
            Text(content.avatarLetter)
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

/// The elapsed time while a task runs or has run (stopped at a pause, a request, done); `Text(timerInterval:)` counts
/// on its own, so no update is needed for it.
struct RelayActivityClock: View {
    let content: RelayActivityContent

    var body: some View {
        if content.started > 0 {
            let start = Date(timeIntervalSince1970: TimeInterval(content.started))
            let pause = content.stopped > 0 ? Date(timeIntervalSince1970: TimeInterval(max(content.stopped, content.started))) : nil
            Text(timerInterval: start ... Date.distantFuture, pauseTime: pause, countsDown: false, showsHours: true)
                .multilineTextAlignment(.trailing)
        } else if content.state == .backgroundOnly {
            Text(content.playing ? "▶︎" : "⏸")
        }
    }
}

struct RelayActivityCompactTrailing: View {
    let content: RelayActivityContent

    var body: some View {
        switch content.state {
        case .needsYou:
            Text(content.strings.needsYou)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(RelayActivityColors.orange)
                .lineLimit(1)
        case .confirm:
            Text("?")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(RelayActivityColors.purple)
        case .done:
            Text(content.steps > 0 ? "✓ \(content.steps)" : "✓")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
        default:
            Text(content.compactTrailing)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

struct RelayActivityExpandedBottom: View {
    let content: RelayActivityContent
    let stale: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                let detail = content.detail(details: true)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                RelayActivityFootnote(content: content, stale: stale)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if content.wantsPerson, let url = content.url {
                Link(destination: url) {
                    Text(content.strings.open)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(RelayActivityColors.accent(content)))
                }
            }
        }
        .padding(.horizontal, 4)
    }
}

/// «и ещё 2» · «Relay не отвечает» (the app stopped updating while the agent worked).
struct RelayActivityFootnote: View {
    let content: RelayActivityContent
    let stale: Bool

    var body: some View {
        let parts = [content.moreText, stale ? content.strings.activityStale : ""].filter { !$0.isEmpty }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// The lock screen (and the banner on phones without a Dynamic Island). The generic tier unless the person turned
/// «Подробности на заблокированном экране» on.
struct RelayActivityLockScreenView: View {
    let content: RelayActivityContent
    let stale: Bool

    var body: some View {
        let details = content.showsDetails(lockScreen: true)
        HStack(alignment: .center, spacing: 12) {
            RelayActivityAvatar(content: content, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(content.headline(details: details))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(content.wantsPerson ? RelayActivityColors.accent(content) : .primary)
                    .lineLimit(2)
                let detail = content.detail(details: details)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                RelayActivityFootnote(content: content, stale: stale)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 6) {
                RelayActivityClock(content: content)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 72, alignment: .trailing)
                if content.wantsPerson, let url = content.url {
                    Link(destination: url) {
                        Text(content.strings.open)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(RelayActivityColors.accent(content)))
                    }
                }
            }
        }
        .padding(16)
        .opacity(stale ? 0.55 : 1.0)
        .activitySystemActionForegroundColor(RelayActivityColors.accent(content))
    }
}
