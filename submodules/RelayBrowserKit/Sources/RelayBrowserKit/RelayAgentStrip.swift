import Foundation

/// The agent's state as Telegram's call bar (docs/relay-agent-status-strip.md): one line in the status bar strip that
/// moves the navigation bars down (`NavigationController.setForceInCallStatusBar`), or, during a call, in the thin row
/// under the call's bar. Pure: what the strip says and in which tint, from the island's model.
///
/// «Агент работает · DNS · корзина» (violet) while an agent works; «Нужны вы · Запись МИД · Минск» (orange) when one
/// needs the person; «✓ Готово · DNS · корзина» for `doneLinger` seconds once the last one finished, then nothing (the
/// strip leaves as the call bar does); «🌐 2 фоновые вкладки» for the app's background tabs alone.
public struct RelayAgentStrip: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case working
        case needsYou
        case done
        case background
    }

    public enum Tint: String, Hashable, Sendable {
        /// The agent's violet (`RelayIslandView.agentColor`).
        case agent
        /// The request's orange (`RelayIslandView.needColor`).
        case attention
    }

    public var kind: Kind
    public var text: String
    /// The task the strip speaks for (its tap opens it); nil for the background tabs.
    public var taskId: String?

    public var tint: Tint {
        return self.kind == .needsYou ? .attention : .agent
    }

    /// How long «✓ Готово» stays before the strip leaves.
    public static let doneLinger: TimeInterval = 4.0

    public init(kind: Kind, text: String, taskId: String?) {
        self.kind = kind
        self.text = text
        self.taskId = taskId
    }

    /// The task's name as the strip shows it: its title, else its site, else the bot.
    static func name(_ task: RelayIslandModel.Task) -> String {
        if !task.title.isEmpty {
            return task.title
        }
        if !task.site.isEmpty {
            return task.site
        }
        return task.bot
    }

    /// A task still in the bot's turn (not finished): working, waiting between commands, needing the person, or with
    /// the person.
    static func isActive(_ task: RelayIslandModel.Task) -> Bool {
        return task.state != .waiting || task.finishedAt == nil
    }

    /// What the strip shows at `now`; nil when it is not shown.
    public static func make(_ model: RelayIslandModel, strings: AgentStrings, now: Date) -> RelayAgentStrip? {
        let active = model.tasks.filter(RelayAgentStrip.isActive)
        if let needs = active.first(where: { $0.state == .needsYou }) {
            return RelayAgentStrip(kind: .needsYou, text: strings.needsYou + " · " + RelayAgentStrip.name(needs) + RelayAgentStrip.more(active.count), taskId: needs.id)
        }
        if model.pendingQuestion {
            return RelayAgentStrip(kind: .needsYou, text: strings.needsYou, taskId: nil)
        }
        if let front = active.first(where: { $0.state == .working }) ?? active.first {
            let state = front.state == .personHasPage ? strings.youHaveThePage : strings.agentWorking
            return RelayAgentStrip(kind: .working, text: state + " · " + RelayAgentStrip.name(front) + RelayAgentStrip.more(active.count), taskId: front.id)
        }
        let finished = model.tasks.compactMap { task -> (RelayIslandModel.Task, Date)? in
            guard let at = task.finishedAt, task.state == .waiting else { return nil }
            return (task, at)
        }
        if let (task, at) = finished.max(by: { $0.1 < $1.1 }), now.timeIntervalSince(at) < RelayAgentStrip.doneLinger, now >= at {
            return RelayAgentStrip(kind: .done, text: "✓ " + strings.done + " · " + RelayAgentStrip.name(task), taskId: task.id)
        }
        if model.backgroundCount > 0 {
            let icon = model.backgroundIcon.isEmpty ? "🌐" : model.backgroundIcon
            return RelayAgentStrip(kind: .background, text: icon + " " + strings.backgroundTabsCount(model.backgroundCount), taskId: nil)
        }
        return nil
    }

    /// When the strip changes by itself (a «✓ Готово» ends), so the app draws it again then; nil when it does not.
    public static func nextChange(_ model: RelayIslandModel, now: Date) -> Date? {
        guard !model.tasks.contains(where: RelayAgentStrip.isActive), !model.pendingQuestion else {
            return nil
        }
        let ends = model.tasks.compactMap { task -> Date? in
            guard let at = task.finishedAt, task.state == .waiting else { return nil }
            let end = at.addingTimeInterval(RelayAgentStrip.doneLinger)
            return end > now ? end : nil
        }
        return ends.min()
    }

    /// « +1» when more tasks than the one named are in their turn.
    static func more(_ count: Int) -> String {
        return count > 1 ? " +\(count - 1)" : ""
    }
}
