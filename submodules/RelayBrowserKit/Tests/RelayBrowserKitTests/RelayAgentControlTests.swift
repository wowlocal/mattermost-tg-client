import Foundation
import Testing
@testable import RelayBrowserKit

/// Agent control's pure half (docs/relay-agent-control.md): routes and relay://go links, the settings catalog, value
/// coercion and the list query.
struct RelayRouteTests {
    @Test func everyDestinationRoundTripsThroughItsLink() throws {
        let samples: [RelayRoute] = [
            RelayRoute(to: .chats), RelayRoute(to: .chat, fields: ["channel": "~town-square"]),
            RelayRoute(to: .thread, fields: ["post": "abcdefghijklmnopqrstuvwxyz"]),
            RelayRoute(to: .thread, fields: ["query": "релиз 2.4 & план"]),
            RelayRoute(to: .message, fields: ["post": "p1"]), RelayRoute(to: .profile, fields: ["user": "@carol"]),
            RelayRoute(to: .settings, fields: ["page": "notifications", "setting": "notifications.push"]),
            RelayRoute(to: .hub), RelayRoute(to: .apps), RelayRoute(to: .app, fields: ["app": "weather"]),
            RelayRoute(to: .browser, fields: ["url": "https://example.com/a?b=c&d=e+f"]),
            RelayRoute(to: .search, fields: ["query": "1+1=2"]), RelayRoute(to: .folder, fields: ["folder": "Engineering"]),
            RelayRoute(to: .agent), RelayRoute(to: .back),
        ]
        for route in samples {
            let parsed = try #require(RelayRoute.parse(url: route.url))
            #expect(try parsed.get() == route, "\(route.url)")
        }
    }

    @Test func linkMatchesHermesFormat() {
        // tools/hermes-relay-browser agent_control.route_link prints the same order: to first, then the fields.
        #expect(RelayRoute(to: .settings, fields: ["page": "appearance"]).url.absoluteString == "relay://go?to=settings&page=appearance")
    }

    @Test func otherRelayHostsAreNotRoutes() {
        #expect(RelayRoute.parse(url: URL(string: "relay://agent?task=x")!) == nil)
        #expect(RelayRoute.parse(url: URL(string: "relay://chat.example.com/team/pl/abc")!) == nil)
        #expect(RelayRoute.parse(url: URL(string: "https://go/x")!) == nil)
    }

    @Test func badRoutes() {
        #expect(RelayRoute.parse(json: ["to": "moon"]) == .failure(.unknownDestination("moon")))
        #expect(RelayRoute.parse(json: ["to": "thread"]) == .failure(.missingField("post|query")))
        #expect(RelayRoute.parse(json: ["to": "browser", "url": "javascript:alert(1)"]) == .failure(.missingField("url")))
        #expect(RelayRoute.parse(json: ["to": "Message", "post": 12]) == .success(RelayRoute(to: .message, fields: ["post": "12"])))
        // Unknown fields are dropped, empty ones too.
        #expect(RelayRoute.parse(json: ["to": "hub", "evil": "x", "page": ""]) == .success(RelayRoute(to: .hub)))
    }
}

struct RelaySettingsCatalogTests {
    @Test func idsAreUniqueAndPagesExist() {
        let ids = RelaySettingsCatalog.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        for d in RelaySettingsCatalog.all where !d.perChat {
            #expect(RelaySettingsCatalog.page(d.page) != nil, "\(d.id) page \(d.page)")
        }
        for d in RelaySettingsCatalog.all where d.kind == .enumeration && d.id != "relay.agent.bot" {
            #expect(!d.options.isEmpty, "\(d.id)")
        }
    }

    @Test func boolCoercion() throws {
        let d = try #require(RelaySettingsCatalog.descriptor("appearance.night_mode"))
        for raw: Any in [true, "on", "вкл", 1, "TRUE"] { #expect(d.coerce(raw) == .success(.bool(true)), "\(raw)") }
        for raw: Any in [false, "off", "выкл", 0] { #expect(d.coerce(raw) == .success(.bool(false)), "\(raw)") }
        #expect(d.coerce("maybe") == .failure(.badValue("true or false")))
    }

    @Test func enumCoercionByValueOrTitle() throws {
        let d = try #require(RelaySettingsCatalog.descriptor("appearance.theme"))
        #expect(d.coerce("night") == .success(.option("night")))
        #expect(d.coerce("Ночная") == .success(.option("night")))
        #expect(d.coerce("NIGHT") == .success(.option("night")))
        if case .failure(.badValue(let allowed)) = d.coerce("huge") { #expect(allowed.contains("night")) } else { Issue.record("huge accepted") }
    }

    @Test func intRangeActionAndPage() throws {
        let corners = try #require(RelaySettingsCatalog.descriptor("appearance.message_corners"))
        #expect(corners.coerce(12) == .success(.int(12)))
        #expect(corners.coerce("30") == .failure(.badValue("8…16")))
        let clear = try #require(RelaySettingsCatalog.descriptor("storage.clear_cache"))
        #expect(clear.destructive && clear.coerce("run") == .success(.run))
        #expect(clear.coerce(false) == .failure(.badValue("\"run\"")))
        let passcode = try #require(RelaySettingsCatalog.descriptor("privacy.passcode"))
        #expect(passcode.coerce(true) == .failure(.notSettable))
    }

    @Test func queryFindsSettingsInEitherLanguage() {
        func ids(_ q: String) -> [String] { RelaySettingsCatalog.all.filter { $0.matches(q) }.map(\.id) }
        #expect(ids("тёмную тему").contains("appearance.night_mode"))
        #expect(ids("dark mode").contains("appearance.night_mode"))
        #expect(ids("выключи уведомления").contains("chat.mute"))
        #expect(ids("размер текста").first == "appearance.text_size")
        #expect(ids("прокси").isEmpty)
    }

    @Test func pathsAndValueTitles() throws {
        let d = try #require(RelaySettingsCatalog.descriptor("appearance.night_mode"))
        #expect(RelaySettingsCatalog.path(d, lang: "ru") == "Настройки › Оформление › Ночной режим")
        #expect(RelaySettingsCatalog.path(d, lang: "en") == "Settings › Appearance › Night Mode")
        // The Agent page is under «Ход работы агентов» (the otter's own row).
        let otter = try #require(RelaySettingsCatalog.descriptor("relay.otter"))
        #expect(RelaySettingsCatalog.path(otter, lang: "ru") == "Настройки › Ход работы агентов › Агент › Плавающая выдра")
        #expect(RelaySettingsCatalog.path(otter, lang: "en") == "Settings › Agent Progress › Agent › Floating Otter")
        let model = try #require(RelaySettingsCatalog.descriptor("relay.agent.model"))
        #expect(RelaySettingsCatalog.path(model, lang: "ru") == "Настройки › Ход работы агентов › Агент › Модель агента")
        #expect(RelaySettingsCatalog.page("agent_model")?.path == "relay:agent-model")
        #expect(d.valueTitle(true, lang: "ru") == "Вкл")
        let theme = try #require(RelaySettingsCatalog.descriptor("appearance.theme"))
        #expect(theme.valueTitle("night", lang: "en") == "Night")
    }

    @Test func sharedVectorsMatchTheCatalog() throws {
        // The JSON Android tests against: when the catalog changes, the failing run prints the new file.
        let data = try JSONSerialization.data(withJSONObject: RelaySettingsCatalog.json(), options: [.prettyPrinted, .sortedKeys])
        let url = try #require(Bundle.module.url(forResource: "settings_catalog", withExtension: "json"))
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]]
        let now = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        let same = stored.map { NSArray(array: $0) } == now.map { NSArray(array: $0) }
        if !same {
            // Copy the vectors from the log into Resources/settings_catalog.json (sorted keys, 2-space indent).
            print("RELAY_VECTORS_BEGIN" + String(decoding: data, as: UTF8.self) + "RELAY_VECTORS_END")
        }
        #expect(same)
    }
}
