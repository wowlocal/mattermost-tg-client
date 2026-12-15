import Foundation

// Live Hub cards (docs/relay-hub-live.md): a Hub card backed by one of its bot's Apps widgets. The phone runs that
// widget offscreen (RelayHubLiveRunner.swift), the widget reports the card's fields with `relay.widget.card(...)`, and
// the card shows them with a "checked HH:MM" stamp. This file is the pure part: the binding, this device's state of a
// live card, the due rule and the outcome of a run (shared vectors: infra/relay-browser/hub/live-vectors.json, which
// Android's `HubLive` runs too), and the card's stamp and needs-you texts.

/// The bot's binding of a card to one of its Apps widgets (`live: {app, widget, every}` in the list).
public struct RelayHubLiveBinding: Equatable, Codable {
    public var app: String
    public var widget: String
    /// Seconds between background checks (300 … 86400; 900 by default).
    public var every: Double

    public static let defaultEvery: Double = 900.0

    public init(app: String, widget: String, every: Double = RelayHubLiveBinding.defaultEvery) {
        self.app = app
        self.widget = widget
        self.every = every
    }

    /// From the list's `live` object; nil when it is missing or unreadable.
    public init?(json: Any?) {
        guard let object = json as? [String: Any], let app = RelayHubJSON.string(object["app"]), !app.isEmpty, let widget = RelayHubJSON.string(object["widget"]), !widget.isEmpty else {
            return nil
        }
        let every = RelayHubJSON.double(object["every"]) ?? RelayHubLiveBinding.defaultEvery
        self.init(app: app.lowercased(), widget: widget, every: min(86400.0, max(300.0, every)))
    }
}

/// This device's view of a live card: what the store hands out with the widget (never from the server).
public struct RelayHubLiveCard: Equatable, Codable {
    public var status: RelayHubLiveStatus
    public var blockers: [String]

    public init(status: RelayHubLiveStatus, blockers: [String] = []) {
        self.status = status
        self.blockers = blockers
    }
}

public enum RelayHubLiveStatus: String, Codable, Equatable {
    case none
    case ok
    case needsPerson = "needs_person"
    case error
}

public enum RelayHubLiveTrigger: String, Equatable {
    /// The person revealed the Hub (the band whole, the panel opened).
    case reveal
    /// iOS background refresh.
    case background
    /// The source app's head or data changed.
    case appChange = "app_change"
    /// The person tapped a card that needs them: the run shows the page to them.
    case tap
}

/// This device's state of one live card (`relay-hub/<account>/live.json`), keyed by the widget's id and creation
/// time, so a removed and re-posted slug starts clean.
public struct RelayHubLiveLocal: Equatable, Codable {
    /// The widget's `created_at` (ms) this state belongs to.
    public var createdAt: Int64
    /// The last good fields a run (or a tile) reported here (JSON text), and when that value was obtained.
    public var fields: String?
    public var at: Date?
    public var status: RelayHubLiveStatus
    public var blockers: [String]
    /// The page that needs the person (needs_person); this device only.
    public var url: String?
    /// Why the last run failed (error), for the debug state and the app's log.
    public var reason: String?
    public var lastAttempt: Date?
    /// Consecutive runs that ended in the current non-ok status.
    public var failures: Int
    /// `fields` not yet accepted by the server.
    public var pending: Bool
    /// The last time a tile on screen updated this card (at most once a minute).
    public var lastTileCard: Date?

    public init(createdAt: Int64, fields: String? = nil, at: Date? = nil, status: RelayHubLiveStatus = .none, blockers: [String] = [], url: String? = nil, reason: String? = nil, lastAttempt: Date? = nil, failures: Int = 0, pending: Bool = false, lastTileCard: Date? = nil) {
        self.createdAt = createdAt
        self.fields = fields
        self.at = at
        self.status = status
        self.blockers = blockers
        self.url = url
        self.reason = reason
        self.lastAttempt = lastAttempt
        self.failures = failures
        self.pending = pending
        self.lastTileCard = lastTileCard
    }
}

public enum RelayHubLive {
    /// No run within a minute of the last attempt (any trigger but the person's tap).
    public static let minimumGap: TimeInterval = 60.0
    /// A reveal refreshes a card older than this even when its `every` is longer.
    public static let revealFreshness: TimeInterval = 300.0
    public static let errorBackoffBase: TimeInterval = 120.0
    public static let needsPersonBackoffBase: TimeInterval = 1800.0
    public static let needsPersonBackoffCap: TimeInterval = 86400.0
    /// At most this many runs per reveal.
    public static let perReveal = 4
    /// A foreground run's budget; a background run gets what is left of the task (at least `backgroundMinimum`).
    public static let foregroundBudget: TimeInterval = 25.0
    public static let backgroundMinimum: TimeInterval = 8.0
    /// The person's run waits for them (sign-in, a check) as long as the browse's own person timeout allows.
    public static let personBudget: TimeInterval = 300.0
    /// A PUT when the fields changed, or when the server's `checked_at` is older than `every` × this.
    public static let resendFraction = 0.5

    // MARK: When a card is due (live-vectors.json "due")

    public static func isDue(now: Date, every: TimeInterval, lastGood: Date?, lastAttempt: Date?, status: RelayHubLiveStatus, failures: Int, trigger: RelayHubLiveTrigger, excluded: Bool) -> Bool {
        if excluded {
            return false
        }
        if trigger == .tap {
            return true
        }
        let failures = max(1, failures)
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < self.minimumGap {
            return false
        }
        let errorBackoff = min(self.errorBackoffBase * pow(2.0, Double(min(failures - 1, 30))), every)
        if status == .needsPerson {
            switch trigger {
            case .background, .appChange:
                return false
            default:
                guard let lastAttempt else {
                    return true
                }
                let backoff = min(self.needsPersonBackoffBase * pow(2.0, Double(min(failures - 1, 30))), self.needsPersonBackoffCap)
                return now.timeIntervalSince(lastAttempt) >= backoff
            }
        }
        if trigger == .appChange {
            if status == .error, let lastAttempt, now.timeIntervalSince(lastAttempt) < errorBackoff {
                return false
            }
            return true
        }
        let threshold = trigger == .reveal ? min(every, self.revealFreshness) : every
        if let lastGood, now.timeIntervalSince(lastGood) < threshold {
            return false
        }
        if status == .error, let lastAttempt, now.timeIntervalSince(lastAttempt) < errorBackoff {
            return false
        }
        return true
    }

    // MARK: What a run found (live-vectors.json "outcome")

    /// A `relay.fetch` / `relay.browse` the run's page made: its activity-log code (`ok`, `http_403`, `network`,
    /// `needs_person`, …), and for a browse that needed the person its blockers and page.
    public struct Helper: Equatable {
        public var kind: String
        public var code: String
        public var blockers: [String]
        public var url: String?

        public init(kind: String, code: String, blockers: [String] = [], url: String? = nil) {
            self.kind = kind
            self.code = code
            self.blockers = blockers
            self.url = url
        }
    }

    /// One `relay.widget.card(fields, {at})` call: the fields as JSON text, when it was made, the value's own time.
    public struct CardCall: Equatable {
        public var fields: String
        public var calledAt: Date
        public var at: Date?

        public init(fields: String, calledAt: Date, at: Date? = nil) {
            self.fields = fields
            self.calledAt = calledAt
            self.at = at
        }
    }

    /// One `relay.widget.needsPerson({blocker, url})` call.
    public struct NeedsCall: Equatable {
        public var blocker: String?
        public var url: String?

        public init(blocker: String?, url: String?) {
            self.blocker = blocker
            self.url = url
        }
    }

    public struct Outcome: Equatable {
        public var status: RelayHubLiveStatus
        public var fields: String?
        public var at: Date?
        public var blockers: [String]
        public var url: String?
        public var reason: String?

        public init(status: RelayHubLiveStatus, fields: String? = nil, at: Date? = nil, blockers: [String] = [], url: String? = nil, reason: String? = nil) {
            self.status = status
            self.fields = fields
            self.at = at
            self.blockers = blockers
            self.url = url
            self.reason = reason
        }
    }

    public static func outcome(cards: [CardCall], needs: [NeedsCall], helpers: [Helper], timedOut: Bool, failure: String? = nil) -> Outcome {
        let needing = helpers.filter { $0.code == "needs_person" }
        if !needing.isEmpty || !needs.isEmpty {
            // A failure branch often re-sends the cached value: it must not move the stamp.
            var blockers: [String] = []
            var url: String?
            for helper in needing {
                for blocker in helper.blockers where !blockers.contains(blocker) {
                    blockers.append(blocker)
                }
                if url == nil {
                    url = helper.url
                }
            }
            for call in needs {
                if let blocker = call.blocker, !blocker.isEmpty, !blockers.contains(blocker) {
                    blockers.append(blocker)
                }
                if url == nil {
                    url = call.url
                }
            }
            return Outcome(status: .needsPerson, blockers: blockers, url: url)
        }
        if !helpers.isEmpty, !helpers.contains(where: { $0.code == "ok" }) {
            return Outcome(status: .error, reason: helpers[0].code)
        }
        if let last = cards.last {
            let at = last.at.map { min($0, last.calledAt) } ?? last.calledAt
            return Outcome(status: .ok, fields: last.fields, at: at)
        }
        return Outcome(status: .error, reason: failure ?? (timedOut ? "timeout" : "no_card"))
    }

    // MARK: The card's texts

    /// The stamp: "14:05" today ("checked 14:05" on a full-width card), else the weekday within a week, else "8 Dec".
    /// On a half card (`wide` false) today's time drops the day period: "10:18", not "10:18 PM" (QA 2026-12-14: the
    /// stamp took the title's room, "Москва,…"; the title keeps priority).
    public static func stampText(checked: Date, now: Date, wide: Bool, calendar: Calendar = .current, locale: Locale = RelayAppsStrings.current.locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(checked, inSameDayAs: now) {
            let twelveHour = (DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "").contains("a")
            if !wide && twelveHour {
                formatter.dateFormat = "h:mm"
            } else {
                formatter.setLocalizedDateFormatFromTemplate("jmm")
            }
            let time = formatter.string(from: checked)
            return wide ? RelayAppsStrings.current.checked(time) : time
        }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: checked), to: calendar.startOfDay(for: now)).day, days >= 0, days < 7 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("dMMM")
        }
        return formatter.string(from: checked)
    }

    /// What the person is needed for: login → sign in, two_factor → code, captcha / challenge → check.
    public static func needsLabel(blockers: [String]) -> String {
        if blockers.contains("login") {
            return RelayAppsStrings.current.signIn
        }
        if blockers.contains("two_factor") {
            return RelayAppsStrings.current.code
        }
        if blockers.contains("captcha") || blockers.contains("challenge") {
            return RelayAppsStrings.current.check
        }
        return RelayAppsStrings.current.needsYou
    }

    /// The fields a page reported, as compact JSON text with sorted keys; nil when they are not an object or too big.
    public static func fieldsText(_ value: Any?) -> String? {
        guard let object = value as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), data.count <= 1024 else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// A time a page passed (`{at}`: ms since 1970, or seconds when small); nil when absent or unreadable.
    public static func pageTime(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, !RelayHubCardContent.isBool(number), number.doubleValue.isFinite, number.doubleValue > 0 else {
            return nil
        }
        let raw = number.doubleValue
        return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000.0 : raw)
    }

    /// The fields to put on the card: the device's `fields` with the stored title kept when they have none.
    public static func merged(fields: String, keepingTitleOf stored: String?) -> String {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(fields.utf8))) as? [String: Any] else {
            return fields
        }
        if object["title"] == nil, let stored, let old = (try? JSONSerialization.jsonObject(with: Data(stored.utf8))) as? [String: Any], let title = old["title"] {
            object["title"] = title
        }
        return self.fieldsText(object) ?? fields
    }
}
