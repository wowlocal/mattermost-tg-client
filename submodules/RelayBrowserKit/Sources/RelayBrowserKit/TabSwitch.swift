import Foundation

/// What the tab overview does when the person picks a card or «+» (docs/relay-qa-checklist.md, «Вкладки»): Safari's
/// model, on Telegram's minimized browsers. Switching never replaces or closes a page: the browsers on screen are put
/// away first — the person's own page minimizes into Telegram's strip (so it stays a tab in «Ваши»), a watched agent
/// page goes back offscreen (its task goes on; its card stays in «Задачи агента») — then the picked tab comes forward.
/// Picking the tab already on screen only closes the overview.
public enum TabSwitch {
    public enum Kind: String, Hashable, Sendable {
        /// The person's own browser (a minimized one is a tab in «Ваши»).
        case own
        /// An agent's page the person watches (back offscreen when put away).
        case agent
    }

    /// A browser on screen now (the browsers at the top of the navigation, not minimized), bottom to top.
    public struct Shown: Hashable, Sendable {
        public var id: String
        public var kind: Kind

        public init(id: String, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }

    public enum Target: Hashable, Sendable {
        /// «+»: a new browser on the start page.
        case newTab
        /// A card in «Ваши» (minimized, or on screen).
        case own(String)
        /// A card in «Задачи агента».
        case agent(String)
        /// A card in «Фоновые»: its page in a browser of the person's.
        case background(String)
        /// ⧉'s «Открыть закрытую вкладку» (browser UI v4, UI4-4): the page closed last, in a new tab of the person's.
        case reopen(String)
    }

    public enum Step: Hashable, Sendable {
        /// The person's browser goes into the minimized strip.
        case minimize(String)
        /// The watched agent page goes back offscreen.
        case unwatch(String)
        case openStartPage
        case maximize(String)
        case watch(String)
        case showBackground(String)
        /// A page in a new browser of the person's (`reopen`).
        case openPage(String)
    }

    /// The steps in order: put-aways (top first), then the target. Empty: the target is the only page on screen
    /// already, nothing to do but close the overview.
    public static func plan(shown: [Shown], target: Target) -> [Step] {
        let keep: String?
        switch target {
        case let .own(id), let .agent(id):
            keep = id
        case .newTab, .background, .reopen:
            keep = nil
        }
        // Only what covers the target goes away: a target already shown keeps the pages under it (review 3).
        let keptIndex = keep.flatMap { id in shown.firstIndex { $0.id == id } }
        let covering = keptIndex.map { Array(shown[($0 + 1)...]) } ?? shown
        var steps: [Step] = []
        for screen in covering.reversed() {
            steps.append(screen.kind == .own ? .minimize(screen.id) : .unwatch(screen.id))
        }
        let onScreen = keptIndex != nil
        switch target {
        case .newTab:
            steps.append(.openStartPage)
        case let .own(id):
            if !onScreen {
                steps.append(.maximize(id))
            }
        case let .agent(id):
            if !onScreen {
                steps.append(.watch(id))
            }
        case let .background(id):
            steps.append(.showBackground(id))
        case let .reopen(url):
            steps.append(.openPage(url))
        }
        return steps
    }
}
