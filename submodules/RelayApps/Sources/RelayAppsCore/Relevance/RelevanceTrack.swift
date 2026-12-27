import Foundation

/// Stocks (design §3.5): a level derived from the app's event log every time, so it cannot drift between devices.
///
/// ```json
/// "beans": { "kind": "stock", "unit": "g",
///            "add": { "on": "buy-beans.done", "amount": "grams", "default": 1000, "at": "delivery_at" },
///            "set": { "on": "counted", "amount": "grams" },
///            "use": { "on": "brewed", "amount": 18 },
///            "rate": { "per_day": 36, "learn": true } }
/// ```
///
/// - `set` states the level; `add` adds `amount` (a number, or an event prop with `default`) at the prop `at` (a
///   delivery) or the event's time; `use` takes `amount`.
/// - With `use` events the level is a step function and the rate is the last 14 days' use ÷ 14 (three uses or more,
///   else `rate.per_day`). Without them the level falls at the rate: with `learn` and two purchases, the median of the
///   last three implied rates (amount ÷ days to the next purchase, intervals under a day ignored), else `per_day`.
/// - Unknown (no purchase yet, no rate) is nil.
enum RelevanceTrack {
    private enum Kind {
        case set, add, use
    }

    private struct Move {
        let t: Double
        let kind: Kind
        let n: Double
        let seq: Int
    }

    /// The stock at `now`. `events` in log order.
    static func stock(config: RelexValue, events: [RelexEvent], now: Double) -> RelexStock {
        let D = Relex.dayMs
        func part(_ key: String) -> RelexValue? {
            let r = config[key]
            return r.isPresent ? r : nil
        }
        func amount(_ rule: RelexValue, _ e: RelexEvent) -> Double {
            let a = rule["amount"]
            if let n = a.number {
                return n
            }
            if case let .string(prop) = a, let n = e.props[prop].number {
                return n
            }
            return rule["default"].number ?? 0
        }
        func effective(_ rule: RelexValue, _ e: RelexEvent) -> Double {
            if case let .string(prop) = rule["at"], !prop.isEmpty, let n = e.props[prop].number {
                return n
            }
            return e.t
        }
        func on(_ rule: RelexValue, _ e: RelexEvent) -> Bool {
            guard case let .string(name) = rule["on"] else { return false }
            return Relex.scalarsEqual(name, e.type)
        }
        let setRule = part("set"), addRule = part("add"), useRule = part("use"), rate = part("rate")
        var moves: [Move] = []
        for e in events where e.t <= now {
            if let r = setRule, on(r, e) {
                moves.append(Move(t: e.t, kind: .set, n: amount(r, e), seq: moves.count))
            }
            if let r = addRule, on(r, e) {
                moves.append(Move(t: effective(r, e), kind: .add, n: amount(r, e), seq: moves.count))
            }
            if let r = useRule, on(r, e) {
                moves.append(Move(t: e.t, kind: .use, n: amount(r, e), seq: moves.count))
            }
        }
        // A stable sort: ties keep their log order.
        moves.sort { $0.t != $1.t ? $0.t < $1.t : $0.seq < $1.seq }
        var perDay = rate?["per_day"].number
        var horizon = Double.infinity
        for m in moves where m.t > now {
            horizon = Relex.mn(horizon, m.t) // a delivery still to come
        }
        let past = moves.filter { $0.t <= now }
        if useRule != nil {
            let window = 14 * D
            let used = past.filter { $0.kind == .use && $0.t > now - window }
            if used.count >= 3 {
                perDay = used.reduce(0) { $0 + $1.n } / 14
                for m in used {
                    horizon = Relex.mn(horizon, m.t + window)
                }
            }
        } else if rate?["learn"].isPresent == true {
            let adds = past.filter { $0.kind == .add }
            var implied: [Double] = []
            var i = 0
            while i + 1 < adds.count {
                let dt = adds[i + 1].t - adds[i].t
                if dt >= D {
                    implied.append(adds[i].n / (dt / D))
                }
                i += 1
            }
            let lastThree = implied.suffix(3).sorted()
            if !lastThree.isEmpty {
                perDay = lastThree[(lastThree.count - 1) / 2]
            }
        }
        var level = 0.0, at = past.first?.t ?? now, known = false
        let perMs = useRule == nil ? (perDay ?? 0) / D : 0
        for m in past {
            level = Relex.mx(0, level - perMs * (m.t - at))
            at = m.t
            switch m.kind {
            case .set:
                level = m.n
                known = true
            case .add:
                level += m.n
                known = true
            case .use:
                level = Relex.mx(0, level - m.n)
            }
        }
        let current: Double? = known ? Relex.mx(0, level - perMs * (now - at)) : nil
        var stock = RelexStock(level: current, perDay: perDay, slope: (current ?? 0) > 0 ? -perMs : 0, h: horizon)
        if let c = current, c > 0, perMs > 0 {
            stock.h = Relex.mn(stock.h, now + c / perMs)
        }
        return stock
    }
}
