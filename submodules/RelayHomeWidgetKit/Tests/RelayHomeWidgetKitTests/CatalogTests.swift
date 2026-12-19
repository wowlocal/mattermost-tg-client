import Foundation
import Testing
@testable import RelayHomeWidgetKit

@Suite struct CatalogTests {
    func sampleCatalog() -> RelayHomeCatalog {
        let card = RelayHomeItem(key: RelayHomeKey.card(account: "7", bot: "b1", slug: "parcel"), account: "7", kind: .card, bot: "b1", botName: "Виталик", title: "Посылка DHL", placement: "home", template: "progress", fields: "{\"current\":2}", visual: "{\"icon\":\"📦\"}", link: "relay://home?account=7", updatedAt: 5000, checkedAt: 6000, staleAfter: 3600, live: true, slug: "parcel", dataRev: 3)
        let hub = RelayHomeItem(key: RelayHomeKey.card(account: "7", bot: "b1", slug: "build"), account: "7", kind: .card, bot: "b1", botName: "Виталик", title: "Сборка", placement: "hub", template: "stat", updatedAt: 9000)
        let app = RelayHomeItem(key: RelayHomeKey.app(account: "7", app: "zont", widget: "pressure"), account: "7", kind: .app, bot: "b1", botName: "Виталик", title: "Котёл", updatedAt: 100, app: "zont", widget: "pressure", sizes: ["s", "m"])
        return RelayHomeCatalog(writtenAt: 10, accounts: [RelayHomeAccount(recordId: "7", name: "alice", server: "https://chat.example.com", userId: "u1")], items: [app, hub, card])
    }

    @Test func roundTrip() throws {
        let catalog = self.sampleCatalog()
        let data = try JSONEncoder().encode(catalog)
        let decoded = try JSONDecoder().decode(RelayHomeCatalog.self, from: data)
        #expect(decoded == catalog)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"bot_name\""))
        #expect(text.contains("\"checked_at\""))
    }

    @Test func toleratesMissingOptionalKeys() throws {
        let json = "{\"version\":1,\"items\":[{\"key\":\"7|app|a/w\",\"account\":\"7\",\"kind\":\"app\"}]}"
        let decoded = try JSONDecoder().decode(RelayHomeCatalog.self, from: Data(json.utf8))
        #expect(decoded.items.count == 1)
        #expect(decoded.items[0].live == false)
        #expect(decoded.accounts.isEmpty)
    }

    @Test func keys() {
        #expect(RelayHomeKey.card(account: "chat.example.com/u1", bot: "b", slug: "s") == "chat.example.com/u1|b.s")
        #expect(RelayHomeKey.app(account: "7", app: "a", widget: "w") == "7|app|a/w")
        #expect(RelayHomeKey.account(of: "chat.example.com/u1|b.s") == "chat.example.com/u1")
        #expect(RelayHomeKey.account(of: "|x") == nil)
        #expect(RelayHomeKey.account(of: "nobar") == nil)
    }

    @Test func dataTimeIsTheNewerOfWriteAndCheck() {
        var item = self.sampleCatalog().items[2]
        #expect(item.dataTime == 6000)
        item.checkedAt = 10
        #expect(item.dataTime == 5000)
    }

    @Test func pickerOrder() {
        let ordered = RelayHomePicker.order(self.sampleCatalog().items).map(\.title)
        #expect(ordered == ["Посылка DHL", "Сборка", "Котёл"])
    }

    @Test func pickerDefault() {
        let catalog = self.sampleCatalog()
        let appKey = RelayHomeKey.app(account: "7", app: "zont", widget: "pressure")
        #expect(RelayHomePicker.defaultKey(catalog: catalog, pending: appKey) == appKey)
        #expect(RelayHomePicker.defaultKey(catalog: catalog, pending: "7|app|gone/x") == catalog.items[2].key)
        #expect(RelayHomePicker.defaultKey(catalog: catalog, pending: nil) == catalog.items[2].key)
        let none = RelayHomeCatalog(writtenAt: 0, accounts: [], items: [catalog.items[0]])
        #expect(RelayHomePicker.defaultKey(catalog: none, pending: nil) == nil)
    }

    @Test func storeWritesAndReadsAndPendingExpires() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RelayHomeStore(directory: directory)
        #expect(store.readCatalog() == nil)
        #expect(store.writeCatalog(self.sampleCatalog()))
        #expect(store.readCatalog() == self.sampleCatalog())
        let now = Date(timeIntervalSince1970: 1_000_000)
        store.setPendingAdd(key: "k", now: now)
        #expect(store.pendingAdd(now: now.addingTimeInterval(60)) == "k")
        #expect(store.pendingAdd(now: now.addingTimeInterval(16 * 60)) == nil)
        #expect(store.pendingAdd(now: now.addingTimeInterval(-60)) == nil)
    }

    @Test func otherVersionIsIgnored() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RelayHomeStore(directory: directory)
        store.write(Data("{\"version\":99,\"items\":[]}".utf8), to: RelayHomeStore.catalogFile)
        #expect(store.readCatalog() == nil)
    }

    @Test func accountIds() {
        #expect(RelayHomeAccount.id(server: "https://Chat.Example.com/", userId: "u1") == "chat.example.com/u1")
        #expect(RelayHomeAccount.id(server: "http://127.0.0.1:8065", userId: "u1") == "127.0.0.1:8065/u1")
        #expect(RelayHomeAccount.id(server: "https://example.com/mm", userId: "u1") == "example.com/mm/u1")
        let account = RelayHomeAccount(recordId: "42", name: "alice", server: "https://chat.example.com", userId: "u1")
        #expect(account.id == "chat.example.com/u1")
        #expect(account.recordId == "42")
    }

    @Test func groupIdentifier() {
        #expect(RelayHomeStore.groupIdentifier(bundleIdentifier: "org.relaychat.Relay.Widget", isExtension: true) == "group.org.relaychat.Relay")
        #expect(RelayHomeStore.groupIdentifier(bundleIdentifier: "org.relaychat.Relay", isExtension: false) == "group.org.relaychat.Relay")
    }

    /// HOME-F11's simulated clock (`home op=age h=2`): the data reads 2 h older, so a card stale after 1 h shows its
    /// stale footer; 0 changes nothing, and a time never goes below zero.
    @Test func agedItemIsStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000.0)
        let card = RelayHomeItem(key: RelayHomeKey.card(account: "7", bot: "b1", slug: "weather"), account: "7", kind: .card, bot: "b1", botName: "Виталик", title: "Погода", template: "stat", updatedAt: nowMs - 60_000, checkedAt: nowMs - 30_000, staleAfter: 3600)
        #expect(RelayHomeStamp.make(item: card, now: now, lang: "ru")?.stale == false)
        let aged = card.aged(byMilliseconds: 2 * 3600 * 1000)
        #expect(aged.updatedAt == nowMs - 60_000 - 7_200_000)
        #expect(aged.checkedAt == nowMs - 30_000 - 7_200_000)
        #expect(RelayHomeStamp.make(item: aged, now: now, lang: "ru")?.stale == true)
        #expect(card.aged(byMilliseconds: 0) == card)
        #expect(card.aged(byMilliseconds: nowMs * 2).updatedAt == 0)
        // The widget shows the newer of the catalog's and its own fetched copy: both must be aged (rc-3 r8).
        let account = RelayHomeAccount(recordId: "7", name: "alice", server: "https://chat.example.com", userId: "u1")
        let key = RelayHomeKey.card(account: account.id, bot: "b1", slug: "weather")
        var mine = card
        mine.key = key
        mine.account = account.id
        let catalog = RelayHomeCatalog(writtenAt: nowMs - 10_000, accounts: [account], items: [mine.aged(byMilliseconds: 2 * 3600 * 1000)])
        let fetched = RelayHomeFetched(account: account.id, rev: 3, fetchedAt: nowMs - 5_000, items: [mine])
        guard case let .item(fresh) = RelayHomeResolve.resolve(key: key, catalog: catalog, fetched: fetched, overlay: RelayHomeOverlay(), now: nowMs) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeStamp.make(item: fresh, now: now, lang: "ru")?.stale == false)
        guard case let .item(old) = RelayHomeResolve.resolve(key: key, catalog: catalog, fetched: fetched.aged(byMilliseconds: 2 * 3600 * 1000), overlay: RelayHomeOverlay(), now: nowMs) else {
            Issue.record("no item")
            return
        }
        #expect(RelayHomeStamp.make(item: old, now: now, lang: "ru")?.stale == true)
        #expect(fetched.aged(byMilliseconds: 0) == fetched)
        // The debug op shifts by the change (h=2 then h=0 goes back), the catalog's items as the fetched copy's.
        #expect(card.aged(byMilliseconds: 7_200_000).aged(byMilliseconds: -7_200_000) == card)
        let agedCatalog = catalog.aged(byMilliseconds: -7_200_000)
        #expect(agedCatalog.items == [mine])
        #expect(agedCatalog.writtenAt == catalog.writtenAt)
    }
}
