import Foundation
import Testing
@testable import RelayHomeWidgetKit

@Suite struct SyncTests {
    let accountId = "chat.example.com/u1"

    func catalog(items: [RelayHomeItem], writtenAt: Int64 = 100) -> RelayHomeCatalog {
        return RelayHomeCatalog(writtenAt: writtenAt, accounts: [RelayHomeAccount(recordId: "7", name: "alice", server: "https://chat.example.com", userId: "u1")], items: items)
    }

    func score(_ a: Int, _ b: Int, updatedAt: Int64, rev: Int64 = 1) -> RelayHomeItem {
        return RelayHomeItem(key: RelayHomeKey.card(account: self.accountId, bot: "b", slug: "pb"), account: self.accountId, kind: .card, bot: "b", botName: "B", title: "Пиклбол", placement: "home", template: "scoreboard", fields: "{\"sides\":[{\"name\":\"Мы\",\"score\":\(a)},{\"name\":\"Они\",\"score\":\(b)}]}", updatedAt: updatedAt, slug: "pb", dataRev: rev)
    }

    var key: String {
        return RelayHomeKey.card(account: self.accountId, bot: "b", slug: "pb")
    }

    @Test func newerCopyWins() {
        let catalog = self.catalog(items: [self.score(1, 0, updatedAt: 10)])
        let fetched = RelayHomeFetched(account: self.accountId, rev: 3, fetchedAt: 200, items: [self.score(2, 0, updatedAt: 20)])
        guard case let .item(item) = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: fetched, overlay: RelayHomeOverlay()) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeContent.make(item).line == "Мы 2 : 0 Они")
        let older = RelayHomeFetched(account: self.accountId, rev: 3, fetchedAt: 200, items: [self.score(0, 0, updatedAt: 5)])
        guard case let .item(item2) = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: older, overlay: RelayHomeOverlay()) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeContent.make(item2).line == "Мы 1 : 0 Они")
    }

    @Test func overlayAppliesAndClamps() {
        let catalog = self.catalog(items: [self.score(1, 0, updatedAt: 10)])
        let overlay = RelayHomeOverlay(ops: [
            .init(opId: "a", key: self.key, side: 0, delta: 1, at: 1),
            .init(opId: "b", key: self.key, side: 0, delta: 1, at: 2),
            .init(opId: "c", key: self.key, side: 1, delta: -1, at: 3),
            .init(opId: "d", key: "other", side: 1, delta: 5, at: 4),
        ])
        guard case let .item(item) = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: nil, overlay: overlay) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeContent.make(item).line == "Мы 3 : 0 Они")
    }

    @Test func removedWhenTheNewerFetchLacksIt() {
        let catalog = self.catalog(items: [self.score(1, 0, updatedAt: 10)], writtenAt: 100)
        let newer = RelayHomeFetched(account: self.accountId, rev: 4, fetchedAt: 200, items: [])
        #expect(RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: newer, overlay: RelayHomeOverlay()) == .removed)
        let olderFetch = RelayHomeFetched(account: self.accountId, rev: 4, fetchedAt: 50, items: [])
        if case .item = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: olderFetch, overlay: RelayHomeOverlay()) {
        } else {
            Issue.record("an older fetch must not remove the catalog's card")
        }
        #expect(RelayHomeResolve.resolve(key: self.key, catalog: self.catalog(items: []), fetched: nil, overlay: RelayHomeOverlay()) == .removed)
    }

    @Test func anOlderCopyDoesNotKeepARemovedCard() {
        // The app saw the card removed (catalog written at 300 without it); the extension's copy from 200 still has it.
        let catalog = self.catalog(items: [], writtenAt: 300)
        let older = RelayHomeFetched(account: self.accountId, rev: 4, fetchedAt: 200, items: [self.score(1, 0, updatedAt: 10)])
        #expect(RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: older, overlay: RelayHomeOverlay()) == .removed)
        // A copy fetched after the catalog shows a card the app has not seen yet.
        let newer = RelayHomeFetched(account: self.accountId, rev: 5, fetchedAt: 400, items: [self.score(1, 0, updatedAt: 10)])
        if case .item = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: newer, overlay: RelayHomeOverlay()) {
        } else {
            Issue.record("a newer copy shows the new card")
        }
    }

    @Test func expiredIsRemoved() {
        var item = self.score(1, 0, updatedAt: 10)
        item.expiresAt = 1000
        let catalog = self.catalog(items: [item])
        #expect(RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: nil, overlay: RelayHomeOverlay(), now: 1000) == .removed)
        if case .item = RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: nil, overlay: RelayHomeOverlay(), now: 999) {
        } else {
            Issue.record("not expired yet")
        }
    }

    @Test func signedOut() {
        let catalog = self.catalog(items: [self.score(1, 0, updatedAt: 10)])
        #expect(RelayHomeResolve.resolve(key: "other.host/u9|b.pb", catalog: catalog, fetched: nil, overlay: RelayHomeOverlay()) == .signedOut)
        let refused = RelayHomeFetched(account: self.accountId, rev: 0, fetchedAt: 500, items: [], unauthorized: true)
        #expect(RelayHomeResolve.resolve(key: self.key, catalog: catalog, fetched: refused, overlay: RelayHomeOverlay()) == .signedOut)
        // A sign-in again (a newer catalog) clears it.
        let again = self.catalog(items: [self.score(1, 0, updatedAt: 10)], writtenAt: 600)
        if case .signedOut = RelayHomeResolve.resolve(key: self.key, catalog: again, fetched: refused, overlay: RelayHomeOverlay()) {
            Issue.record("a newer catalog wins over an old refusal")
        }
    }

    @Test func placedForgetsAfterTwoDays() {
        var placed = RelayHomePlaced()
        placed.note(key: "k1", family: "systemSmall", now: 1000)
        placed.note(key: "k1", family: "systemMedium", now: 2000)
        #expect(placed.keys["k1"]?.families == ["systemMedium", "systemSmall"])
        placed.note(key: "k2", family: "systemSmall", now: 1000 + RelayHomePlaced.forgetAfterMs + 5000)
        #expect(placed.current(now: 1000 + RelayHomePlaced.forgetAfterMs + 5000) == ["k2"])
    }

    @Test func serverViewDecodes() throws {
        let json = """
        {"rev": 12, "widgets": [
          {"id": "b.parcel", "bot": "b", "bot_username": "vitalik", "bot_display_name": "Виталик", "slug": "parcel", "title": "Посылка",
           "template": "progress", "fields": {"steps": ["a", "b"], "current": 1}, "visual": {"icon": "📦"}, "link": {"chat": true},
           "data_rev": 4, "created_at": 10, "updated_at": 20, "checked_at": 30, "expires_at": 99, "live": {"app": "x", "widget": "y", "every": 900}},
          {"id": "b.x", "bot": "", "slug": "x"}
        ]}
        """
        let list = try #require(RelayHomeServer.decodeList(Data(json.utf8), account: self.accountId))
        #expect(list.rev == 12)
        #expect(list.items.count == 1)
        let item = list.items[0]
        #expect(item.key == "chat.example.com/u1|b.parcel")
        #expect(item.botName == "Виталик")
        #expect(item.live)
        #expect(item.staleAfter == 1800)
        #expect(item.dataTime == 30)
        #expect(RelayHomeContent.make(item).line == "b · 100%")
        #expect(item.link == "{\"chat\":true}")
        #expect(item.expiresAt == 99)
    }

    @Test func actionAnswers() {
        let ok = RelayHomeServer.actionResult(status: 200, body: Data("{\"applied\":[\"a\"],\"duplicate\":[\"b\"],\"fields\":{\"sides\":[]},\"data_rev\":5,\"updated_at\":9}".utf8))
        #expect(ok == .done(.init(done: ["a", "b"], fields: "{\"sides\":[]}", updatedAt: 9, dataRev: 5)))
        #expect(RelayHomeServer.actionResult(status: 409, body: Data()) == .rejected)
        #expect(RelayHomeServer.actionResult(status: 429, body: Data()) == .retry)
        #expect(RelayHomeServer.actionResult(status: 502, body: Data()) == .retry)
    }
}
