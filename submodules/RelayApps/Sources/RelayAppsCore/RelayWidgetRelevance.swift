import Foundation

// The relevance hook (docs/relay-nav-activity-hub.md, §5.2): a provider says, per widget, whether it shows now and how
// strongly it belongs at the top. The engine that decides it is another piece of work; this is only its seam. The Hub
// asks it for every widget each time it arranges its tiles; the Apps grid will ask the same protocol later.

/// What a provider is asked about: one widget on one surface, with the bot's opaque `relevance` object.
public struct RelayWidgetRelevanceSubject: Equatable {
    public enum Surface: String, Equatable {
        case hub
        case apps
    }

    public var surface: Surface
    /// The widget's id on its surface (the Hub: `<bot>.<slug>`; Apps: `<app>/<widget>`).
    public var id: String
    public var bot: String
    public var title: String
    /// The bot's `relevance` object as JSON text (≤ 2 KB), stored and passed on unchanged; nil when it sent none.
    public var relevance: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(surface: Surface, id: String, bot: String, title: String, relevance: String?, createdAt: Date, updatedAt: Date) {
        self.surface = surface
        self.id = id
        self.bot = bot
        self.title = title
        self.relevance = relevance
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The `relevance` object decoded, for providers that read it.
    public var relevanceObject: [String: Any]? {
        guard let relevance, let data = relevance.data(using: .utf8) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// A provider's answer: `{visible, score?, recheck_at?, reason?}`.
public struct RelayWidgetRelevanceVerdict: Equatable {
    /// False: the surface skips the widget (it stays in the store).
    public var visible: Bool
    /// Higher first; used only for widgets the person has not moved. Nil: no opinion, ranked as 50 (the relevance
    /// spec's default priority).
    public var score: Double?
    /// Ask again then (the surface rearranges at the earliest one).
    public var recheckAt: Date?
    /// Why (the DEBUG state and the agent's reports).
    public var reason: String?

    public init(visible: Bool, score: Double? = nil, recheckAt: Date? = nil, reason: String? = nil) {
        self.visible = visible
        self.score = score
        self.recheckAt = recheckAt
        self.reason = reason
    }

    /// The default provider's answer: visible, no score.
    public static let visible = RelayWidgetRelevanceVerdict(visible: true)
}

/// The relevance engine's seam. Called on the main thread, synchronously, once per widget per arrangement: keep it
/// cheap (an answer from state the engine keeps current, not a computation).
public protocol RelayWidgetRelevance {
    func relevance(of subject: RelayWidgetRelevanceSubject, now: Date) -> RelayWidgetRelevanceVerdict
}

/// Every widget visible, none scored: the order is the person's moves, then newest first.
public struct RelayDefaultWidgetRelevance: RelayWidgetRelevance {
    public init() {
    }

    public func relevance(of subject: RelayWidgetRelevanceSubject, now: Date) -> RelayWidgetRelevanceVerdict {
        return .visible
    }
}

/// Where the engine plugs in: set `provider` (and post `didChange` when its answers change without a widget changing,
/// so the surfaces arrange again).
@MainActor
public enum RelayWidgetRelevanceProviders {
    public static var provider: RelayWidgetRelevance = RelayDefaultWidgetRelevance() {
        didSet {
            NotificationCenter.default.post(name: RelayWidgetRelevanceProviders.didChange, object: nil)
        }
    }

    public static let didChange = Notification.Name("RelayWidgetRelevance.didChange")
}
