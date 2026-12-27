import Foundation

/// An account's connection story for diagnostics: the bootstrap's attempts, the WebSocket's states, foreground returns,
/// network path changes and early reconnects, each with the time since the account stopped being connected. 2026-12-07:
/// a phone stayed on "Connecting…" for about 4.5 minutes after returning from iOS Settings, also after a relaunch, and
/// nothing on the device said what it was waiting for. Every recorded line also goes to the log (`connection: …`).
public struct ConnectionTimeline: Sendable {
    public struct Event: Sendable, Equatable {
        /// Seconds (any monotonic clock; the app uses `CFAbsoluteTimeGetCurrent`).
        public var at: Double
        public var kind: String
        public var detail: String
        /// Seconds since the outage began, when the account was not connected at the time.
        public var outage: Double?
    }

    public let capacity: Int
    public private(set) var events: [Event] = []
    /// When the account last stopped being connected (nil while connected). Starts "not connected" at launch.
    public private(set) var notConnectedSince: Double?
    /// The longest outage that ended (seconds), for a quick look in the debug state.
    public private(set) var longestOutage: Double = 0

    public init(capacity: Int = 120, startedAt: Double) {
        self.capacity = max(1, capacity)
        self.notConnectedSince = startedAt
    }

    /// Records an event. `connected` true ends the outage, false starts one if none is open; nil leaves it. Returns the
    /// line to log.
    @discardableResult
    public mutating func record(_ kind: String, _ detail: String = "", at time: Double, connected: Bool? = nil) -> String {
        var outage: Double?
        var ended: Double?
        switch connected {
        case true?:
            if let since = self.notConnectedSince {
                ended = max(0, time - since)
                self.longestOutage = max(self.longestOutage, ended ?? 0)
            }
            self.notConnectedSince = nil
        case false?:
            if self.notConnectedSince == nil {
                self.notConnectedSince = time
            }
            outage = max(0, time - (self.notConnectedSince ?? time))
        case nil:
            outage = self.notConnectedSince.map { max(0, time - $0) }
        }
        let event = Event(at: time, kind: kind, detail: detail, outage: outage)
        self.events.append(event)
        if self.events.count > self.capacity {
            self.events.removeFirst(self.events.count - self.capacity)
        }
        var line = kind
        if !detail.isEmpty {
            line += " \(detail)"
        }
        if let ended {
            line += " (not connected for \(ConnectionTimeline.seconds(ended)))"
        } else if let outage {
            line += " (+\(ConnectionTimeline.seconds(outage)) not connected)"
        }
        return line
    }

    /// The events as lines, oldest first, each with its age relative to `now`.
    public func lines(now: Double) -> [String] {
        return self.events.map { event in
            var line = "-\(ConnectionTimeline.seconds(max(0, now - event.at))) \(event.kind)"
            if !event.detail.isEmpty {
                line += " \(event.detail)"
            }
            if let outage = event.outage {
                line += " [+\(ConnectionTimeline.seconds(outage))]"
            }
            return line
        }
    }

    static func seconds(_ value: Double) -> String {
        return String(format: "%.1fs", value)
    }
}
