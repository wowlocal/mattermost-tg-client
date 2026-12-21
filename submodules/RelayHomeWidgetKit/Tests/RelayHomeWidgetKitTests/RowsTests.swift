import Foundation
import Testing
@testable import RelayHomeWidgetKit

/// Home list bindings (docs/relay-location-widgets.md): order by distance, filter by state, the walking estimate, row
/// ops in the overlay and on the wire.
@Suite struct RowsTests {
    let accountId = "chat.example.com/u1"

    var key: String {
        return RelayHomeKey.card(account: self.accountId, bot: "b", slug: "near")
    }

    // Three Minsk points and one in Mozyr (public addresses).
    let fields = """
    {"title":"Печати","rows":[
      {"id":"gum","label":"ГУМ","detail":"пр. Независимости, 21","lat":53.9006,"lon":27.5590,"link":{"url":"https://2gis.by/directions/points/%7C27.559%2C53.9006","open":"app"}},
      {"id":"vokzal","label":"Вокзал","lat":53.8906,"lon":27.5520},
      {"id":"nemiga","label":"Немига","lat":53.9050,"lon":27.5530},
      {"id":"mozyr","label":"Смачна кава","detail":"пл. Ленина, 9, Мозырь","lat":52.0459,"lon":29.2722},
      {"id":"nopos","label":"Без адреса"}],
     "bind":{"sort":"distance","filter":{"done":false},"show":["walk"]},
     "action":{"type":"toggle","key":"done","label":"Уже есть"},
     "row_state":{"nemiga":{"done":true}}}
    """

    func item(_ fields: String) -> RelayHomeItem {
        return RelayHomeItem(key: self.key, account: self.accountId, kind: .card, bot: "b", botName: "B", title: "Печати", placement: "home", template: "list", fields: fields, updatedAt: 10, slug: "near", dataRev: 1)
    }

    @Test func parsesBindingsAndSkipsPlainLists() {
        let rows = RelayHomeRows.parse(self.fields)
        #expect(rows?.rows.count == 5)
        #expect(rows?.sortByDistance == true)
        #expect(rows?.needsLocation == true)
        #expect(rows?.action?.kind == .toggle)
        #expect(rows?.row("gum")?.link == RelayHomeRowLink(url: "https://2gis.by/directions/points/%7C27.559%2C53.9006", open: "app"))
        #expect(RelayHomeRows.parse("{\"rows\":[{\"label\":\"a\",\"value\":\"1\"}]}") == nil)
    }

    @Test func nearestUndoneFirstAndTheFilterHidesDone() {
        let rows = RelayHomeRows.parse(self.fields)!
        // At the Nemiga metro: Nemiga itself is done, so the nearest drawn is the ГУМ.
        let atNemiga = RelayHomeLocationFix(lat: 53.9055, lon: 27.5535, accuracy: 20, at: 0)
        let drawn = rows.drawn(from: atNemiga)
        #expect(drawn.map(\.row.id) == ["gum", "vokzal", "mozyr", "nopos"])
        #expect(drawn.last?.meters == nil)
        // At the station the station comes first.
        let atStation = RelayHomeLocationFix(lat: 53.8910, lon: 27.5515, accuracy: 20, at: 0)
        #expect(rows.drawn(from: atStation).first?.row.id == "vokzal")
        // No fix: list order, filtered.
        #expect(rows.drawn(from: nil).map(\.row.id) == ["gum", "vokzal", "mozyr", "nopos"])
        #expect(rows.drawn(from: atNemiga, cap: 2).count == 2)
        #expect(rows.hiddenCount == 1)
    }

    @Test func walkingEstimate() {
        let d = RelayHomeWalk.distance(lat1: 53.9006, lon1: 27.5590, lat2: 53.8906, lon2: 27.5520)
        #expect(abs(d - 1213) < 15)
        let walk = RelayHomeWalk.estimate(meters: d)
        #expect(abs(walk.walkMeters - d * 1.25) < 0.001)
        #expect(walk.minutes == 19)
        #expect(RelayHomeWalk.estimate(meters: 3).minutes == 1)
        #expect(RelayHomeWalk.distanceText(meters: 344, lang: "ru") == "340 м")
        #expect(RelayHomeWalk.distanceText(meters: 1516, lang: "ru") == "1,5 км")
        #expect(RelayHomeWalk.distanceText(meters: 1516, lang: "en") == "1.5 km")
        #expect(RelayHomeWalk.distanceText(meters: 236_000, lang: "ru") == "236 км")
        #expect(RelayHomeWalk.minutesText(65, lang: "ru") == "1 ч 5 мин")
        #expect(RelayHomeWalk.minutesText(120, lang: "en") == "2 h")
    }

    @Test func toggleOpsApplyInOrderAndUndo() {
        let mark = RelayHomeOverlay.Op(opId: "a", key: self.key, row: "gum", stateKey: "done", set: .bool(true), add: nil, at: 1)
        let undo = RelayHomeOverlay.Op(opId: "b", key: self.key, row: "gum", stateKey: "done", set: .bool(false), add: nil, at: 2)
        let marked = RelayHomeRows.parse(RelayHomeOverlay.applyRows([mark], to: self.fields))!
        #expect(marked.value(row: "gum", key: "done") == .bool(true))
        #expect(marked.drawn(from: nil).first?.row.id == "vokzal")
        let undone = RelayHomeRows.parse(RelayHomeOverlay.applyRows([mark, undo], to: self.fields))!
        #expect(undone.value(row: "gum", key: "done") == .bool(false))
        #expect(undone.value(row: "nemiga", key: "done") == .bool(true))
    }

    @Test func counterOpsClampToTheActionRange() {
        let fields = "{\"rows\":[{\"id\":\"w\",\"label\":\"Вода\"}],\"action\":{\"type\":\"counter\",\"key\":\"n\",\"label\":\"+1\",\"step\":1,\"min\":0,\"max\":3}}"
        let plus = (0..<5).map { RelayHomeOverlay.Op(opId: "p\($0)", key: self.key, row: "w", stateKey: "n", set: nil, add: 1, at: Int64($0)) }
        #expect(RelayHomeRows.parse(RelayHomeOverlay.applyRows(plus, to: fields))?.value(row: "w", key: "n") == .int(3))
        let minus = RelayHomeOverlay.Op(opId: "m", key: self.key, row: "w", stateKey: "n", set: nil, add: -9, at: 9)
        #expect(RelayHomeRows.parse(RelayHomeOverlay.applyRows([minus], to: fields))?.value(row: "w", key: "n") == .int(0))
    }

    /// Offline then online: the op stays in the overlay (drawn), the server's answer acknowledges it once; a copy with
    /// that answer does not apply it again.
    @Test func resolveAppliesQueuedRowOpsOnceAcknowledged() {
        let catalog = RelayHomeCatalog(writtenAt: 100, accounts: [RelayHomeAccount(recordId: "7", name: "a", server: "https://chat.example.com", userId: "u1")], items: [self.item(self.fields)])
        let op = RelayHomeOverlay.Op(opId: "x1", key: self.key, row: "gum", stateKey: "done", set: .bool(true), add: nil, at: 1)
        let overlay = RelayHomeOverlay(ops: [op])
        guard case let .item(offline) = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: nil, overlay: overlay) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeRows.parse(offline.fields)?.value(row: "gum", key: "done") == .bool(true))
        // The server answered at data_rev 2 with the mark in its fields.
        var answered = self.item(RelayHomeOverlay.applyRows([op], to: self.fields)!)
        answered.updatedAt = 20
        answered.dataRev = 2
        var fetched = RelayHomeFetched(account: self.accountId, rev: 2, fetchedAt: 200, items: [answered])
        fetched.noteAcked(["x1"], dataRev: 2)
        guard case let .item(online) = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: fetched, overlay: overlay) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeRows.parse(online.fields)?.value(row: "gum", key: "done") == .bool(true))
        #expect(online.fields == answered.fields)
    }

    @Test func opsBodyOnTheWire() throws {
        let set = RelayHomeOverlay.Op(opId: "a", key: self.key, row: "gum", stateKey: "done", set: .bool(true), add: nil, at: 1)
        let add = RelayHomeOverlay.Op(opId: "b", key: self.key, row: "w", stateKey: "n", set: nil, add: 2, at: 1)
        let score = RelayHomeOverlay.Op(opId: "c", key: self.key, side: 1, delta: 1, at: 1)
        let body = try #require(RelayHomeServer.opsBody([set, add, score]))
        let ops = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["ops"] as? [[String: Any]])
        #expect(ops[0]["row"] as? String == "gum" && ops[0]["key"] as? String == "done" && ops[0]["set"] as? Bool == true && ops[0]["side"] == nil)
        #expect(ops[1]["add"] as? Int == 2 && ops[1]["set"] == nil)
        #expect(ops[2]["side"] as? Int == 1 && ops[2]["row"] == nil)
        // An overlay written before this version (no row fields) still decodes.
        let old = "{\"ops\":[{\"op_id\":\"z\",\"key\":\"k\",\"side\":0,\"delta\":1,\"at\":5}]}"
        let decoded = try JSONDecoder().decode(RelayHomeOverlay.self, from: Data(old.utf8))
        #expect(decoded.ops.first?.row == nil && decoded.ops.first?.delta == 1)
    }

    @Test func tapFlipsAToggleAndUndoSetsBack() {
        let action = RelayHomeRows.parse(self.fields)!.action!
        #expect(RelayHomeRowOp.tap(action, row: "gum", current: nil).set == .bool(true))
        #expect(RelayHomeRowOp.tap(action, row: "gum", current: .bool(true)).set == .bool(false))
        #expect(RelayHomeRowOp.undo(row: "gum", stateKey: "done", before: .bool(false)).set == .bool(false))
    }
}
