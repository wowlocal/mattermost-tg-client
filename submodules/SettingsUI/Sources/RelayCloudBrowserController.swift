import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import RelayCloudHandoff

// MATTERMOST: Settings › Cloud browser (docs/relay-cloud-handoff.md, "What the person sees"). The setting lives on the
// server (org.relaychat.browser 0.16.0: GET/PUT /v2/cloud/settings, availability in /v2/config's `cloud`); the device
// keeps its last answer in the account's preferences (applicationSpecificPreferencesKey(1002), the same key the agent
// session's host reads: RelayAgentSessionRelay's RelayAgentCloud.swift), so the session follows a change at once.

/// A plugin request with the account's session (`/plugins/org.relaychat.browser/<path>`): status and body, nil when it
/// could not be made. The caller passes MattermostSync's `agentBrowserRequest`.
public typealias RelayCloudBrowserRequest = (_ method: String, _ path: String, _ body: Data?) async -> (status: Int, body: Data)?

private let relayCloudSettingsKey = applicationSpecificPreferencesKey(1002)

/// The screen's words in Telegram's language (`strings.baseLanguageCode`, Relay's rule: "ru", "ru-…", "ru_…" are
/// Russian, the rest English), never the device's.
private struct RelayCloudBrowserTexts: Equatable {
    let russian: Bool

    init(strings: PresentationStrings) {
        let code = strings.baseLanguageCode.lowercased()
        self.russian = code == "ru" || code.hasPrefix("ru-") || code.hasPrefix("ru_")
    }

    private func t(_ ru: String, _ en: String) -> String {
        return self.russian ? ru : en
    }

    var title: String { t("Облачный браузер", "Cloud Browser") }
    var engineHeader: String { t("ДВИЖОК", "ENGINE") }
    var automatic: String { t("Автоматически", "Automatic") }
    var standard: String { t("Стандартный", "Standard") }
    var reliable: String { t("Надёжный", "Reliable") }
    var engineInfo: String { t("«Автоматически»: стандартный движок, а для сайта, где на стандартном не удавалось оставаться в аккаунте, — надёжный.", "Automatic uses Standard, and Reliable for a site that did not stay signed in on Standard before.") }
    var status: String { t("Статус", "Status") }
    var sitesHeader: String { t("САЙТЫ, КОТОРЫЕ ОСТАЮТСЯ НА ТЕЛЕФОНЕ", "SITES KEPT ON THE PHONE") }
    var paragraph: String { t("Когда вы закрываете Relay, страницы, с которыми работает агент, продолжают открываться в облаке и возвращаются, когда вы вернётесь. Пока облачный браузер держит страницу, ваши входы в аккаунты на этих сайтах копируются в него.", "When you close Relay, pages an agent is working on keep running in the cloud, and come back when you return. Your sign-ins for those sites are copied to the cloud browser while it holds the page.") }
    /// Cloud-first (docs/relay-cloud-first.md): the server opens agent pages in the cloud.
    var cloudFirstParagraph: String { t("Агенты открывают страницы в облачном браузере, а не на телефоне: телефон не греется и не тратит заряд. Страница переходит на телефон, только когда нужны вы (вход, код, подтверждение), и возвращается в облако, когда вы нажмёте «Готово». Пока облачный браузер держит страницу, ваши входы в аккаунты на этих сайтах копируются в него.", "Agents open pages in a cloud browser instead of on your phone, so the phone stays cool and keeps its charge. A page comes to your phone only when you are needed (a sign-in, a code, a confirmation) and goes back to the cloud when you tap Done. Your sign-ins for those sites are copied to the cloud browser while it holds the page.") }
    var onByDefault: String { t("Включено по умолчанию.", "On by default.") }
    var checking: String { t("Проверяем сервер…", "Checking the server…") }
    var notAvailable: String { t("Недоступно на этом сервере.", "Not available on this server.") }
    var notEnabled: String { t("Не включено для вашего аккаунта.", "Not enabled for your account.") }
    var turnedOnByAdmin: String { t("Включено администратором.", "Turned on by your administrator.") }
    var unreachable: String { t("Не удалось связаться с сервером.", "The server could not be reached.") }
    var notSaved: String { t("Не удалось сохранить настройку. Попробуйте ещё раз.", "The setting could not be saved. Try again.") }
    var noSites: String { t("Нет. Выберите «Оставлять на телефоне» у задачи в облаке, чтобы её сайт оставался здесь.", "None. Choose Keep on Phone on a task in the cloud to keep its site here.") }
    var sitesInfo: String { t("Страницы этих сайтов никогда не переносятся в облако. Смахните, чтобы удалить сайт.", "Pages of these sites never move to the cloud. Swipe to remove one.") }

    func error(_ error: RelayCloudBrowserError) -> String {
        switch error {
        case .unreachable:
            return self.unreachable
        case .notEnabled:
            return self.notEnabled
        case .notSaved:
            return self.notSaved
        }
    }
}

/// What went wrong, worded when shown (the language can change while the screen is open).
private enum RelayCloudBrowserError: Equatable {
    case unreachable
    case notEnabled
    case notSaved
}

private final class RelayCloudBrowserArguments {
    let toggle: (Bool) -> Void
    let selectTier: (CloudTier) -> Void
    let removeSite: (String) -> Void

    init(toggle: @escaping (Bool) -> Void, selectTier: @escaping (CloudTier) -> Void, removeSite: @escaping (String) -> Void) {
        self.toggle = toggle
        self.selectTier = selectTier
        self.removeSite = removeSite
    }
}

private enum RelayCloudBrowserSection: Int32 {
    case main
    case engine
    case status
    case sites
}

private enum RelayCloudBrowserEntry: ItemListNodeEntry {
    case toggle(title: String, value: Bool, enabled: Bool)
    case info(String)
    case engineHeader(String)
    case tier(CloudTier, title: String, checked: Bool, enabled: Bool)
    case engineInfo(String)
    case status(title: String, line: String)
    case sitesHeader(String)
    case site(index: Int, site: String)
    case sitesInfo(String)

    var section: ItemListSectionId {
        switch self {
        case .toggle, .info:
            return RelayCloudBrowserSection.main.rawValue
        case .engineHeader, .tier, .engineInfo:
            return RelayCloudBrowserSection.engine.rawValue
        case .status:
            return RelayCloudBrowserSection.status.rawValue
        case .sitesHeader, .site, .sitesInfo:
            return RelayCloudBrowserSection.sites.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .toggle:
            return 0
        case .info:
            return 1
        case .engineHeader:
            return 2
        case let .tier(tier, _, _, _):
            return 3 + Int32(CloudTier.allCases.firstIndex(of: tier) ?? 0)
        case .engineInfo:
            return 10
        case .status:
            return 11
        case .sitesHeader:
            return 12
        case let .site(index, _):
            return 100 + Int32(index)
        case .sitesInfo:
            return 99
        }
    }

    static func <(lhs: RelayCloudBrowserEntry, rhs: RelayCloudBrowserEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func ==(lhs: RelayCloudBrowserEntry, rhs: RelayCloudBrowserEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.toggle(a1, a2, a3), .toggle(b1, b2, b3)):
            return a1 == b1 && a2 == b2 && a3 == b3
        case let (.info(a), .info(b)):
            return a == b
        case let (.engineHeader(a), .engineHeader(b)), let (.engineInfo(a), .engineInfo(b)), let (.sitesHeader(a), .sitesHeader(b)):
            return a == b
        case let (.tier(a1, a2, a3, a4), .tier(b1, b2, b3, b4)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.status(a1, a2), .status(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.site(a1, a2), .site(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.sitesInfo(a), .sitesInfo(b)):
            return a == b
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayCloudBrowserArguments
        switch self {
        case let .toggle(title, value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggle(value)
            })
        case let .info(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .engineHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .tier(tier, title, checked, enabled):
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: title, style: .left, checked: checked, enabled: enabled, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectTier(tier)
            })
        case let .engineInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .status(title, line):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: title, label: line, sectionId: self.section, style: .blocks, disclosureStyle: .none, action: nil)
        case let .sitesHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .site(_, site):
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: site, style: .right, checked: false, zeroSeparatorInsets: false, sectionId: self.section, action: {}, deleteAction: {
                arguments.removeSite(site)
            })
        case let .sitesInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private struct RelayCloudBrowserState: Equatable {
    var cache: CloudSettingsCache
    var status: CloudHandoffStatusBoard.Status?
    var loading: Bool
    var error: RelayCloudBrowserError?
}

private func relayCloudBrowserEntries(_ state: RelayCloudBrowserState, texts: RelayCloudBrowserTexts) -> [RelayCloudBrowserEntry] {
    let config = state.cache.config
    let available = config?.available ?? false
    let allowed = config?.allowed ?? false
    let settings = state.cache.settings
    let usable = available && allowed
    var entries: [RelayCloudBrowserEntry] = []
    entries.append(.toggle(title: texts.title, value: usable && settings.enabled, enabled: usable))
    var info = (settings.cloudFirst || config?.cloudFirst == true) ? texts.cloudFirstParagraph : texts.paragraph
    if config == nil, state.loading {
        info += "\n\n" + texts.checking
    } else if !available {
        info += "\n\n" + texts.notAvailable
    } else if !allowed {
        info += "\n\n" + texts.notEnabled
    } else if settings.adminOn, !settings.setByPerson {
        info += "\n\n" + texts.turnedOnByAdmin
    } else if settings.defaultOn, !settings.setByPerson, settings.enabled {
        info += "\n\n" + texts.onByDefault
    }
    if let error = state.error {
        info += "\n\n" + texts.error(error)
    }
    entries.append(.info(info))
    entries.append(.engineHeader(texts.engineHeader))
    let titles: [CloudTier: String] = [.auto: texts.automatic, .standard: texts.standard, .reliable: texts.reliable]
    for tier in CloudTier.allCases {
        entries.append(.tier(tier, title: titles[tier] ?? tier.rawValue, checked: settings.tier == tier, enabled: usable && settings.enabled))
    }
    entries.append(.engineInfo(texts.engineInfo))
    let on = usable && settings.enabled
    let status = state.status ?? CloudHandoffStatusBoard.Status(on: on)
    entries.append(.status(title: texts.status, line: CloudStatusLine.text(on: on, unreachable: status.unreachable, cloudSites: on ? status.cloudSites : [], russian: texts.russian)))
    entries.append(.sitesHeader(texts.sitesHeader))
    for (index, site) in settings.keptOnPhone.enumerated() {
        entries.append(.site(index: index, site: site))
    }
    entries.append(.sitesInfo(settings.keptOnPhone.isEmpty ? texts.noSites : texts.sitesInfo))
    return entries
}

public func relayCloudBrowserController(context: AccountContext, request: @escaping RelayCloudBrowserRequest) -> ViewController {
    let accountKey = "\(context.account.id.int64)"
    let initial = RelayCloudBrowserState(cache: CloudSettingsCache(), status: CloudHandoffStatusBoard.shared.status(account: accountKey), loading: true, error: nil)
    let statePromise = ValuePromise(initial, ignoreRepeated: true)
    let stateValue = Atomic(value: initial)
    let updateState: ((RelayCloudBrowserState) -> RelayCloudBrowserState) -> Void = { f in
        statePromise.set(stateValue.modify { f($0) })
    }

    /// Keeps the server's answer where the agent session reads it.
    let saveCache: (CloudSettingsCache) -> Void = { cache in
        let _ = context.engine.preferences.update(id: relayCloudSettingsKey, { _ in
            return EnginePreferencesEntry(cache)
        }).start()
    }

    let actionsDisposable = DisposableSet()
    // The cache first (at once), then the server.
    actionsDisposable.add((context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: relayCloudSettingsKey))
    |> deliverOnMainQueue).start(next: { entry in
        if let cache = entry?.get(CloudSettingsCache.self) {
            updateState { state in
                var state = state
                if state.cache.savedAt <= cache.savedAt {
                    state.cache = cache
                }
                return state
            }
        }
    }))
    let fetch: () -> Void = {
        Task { @MainActor in
            var cache = stateValue.with { $0.cache }
            guard let configResponse = await request("GET", CloudPaths.config, nil), configResponse.status == 200 else {
                updateState { state in
                    var state = state
                    state.loading = false
                    state.error = .unreachable
                    return state
                }
                return
            }
            cache.config = CloudConfig.decode(configBody: configResponse.body) ?? CloudConfig()
            if cache.config?.available == true, cache.config?.allowed == true, let response = await request("GET", CloudPaths.settings, nil), response.status == 200, let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
                cache.settings = settings
            }
            cache.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
            saveCache(cache)
            updateState { state in
                var state = state
                state.cache = cache
                state.loading = false
                state.error = nil
                return state
            }
        }
    }
    fetch()

    /// `PUT /v2/cloud/settings`: shown at once, saved when the server agrees, taken back when it refuses.
    let put: (CloudSettingsUpdate, (inout CloudSettings) -> Void) -> Void = { update, apply in
        let before = stateValue.with { $0.cache }
        updateState { state in
            var state = state
            apply(&state.cache.settings)
            state.error = nil
            return state
        }
        Task { @MainActor in
            let response = await request("PUT", CloudPaths.settings, JSONEncoder.cloud(update))
            guard let response, response.status < 300 else {
                updateState { state in
                    var state = state
                    state.cache = before
                    state.error = response?.status == 403 ? .notEnabled : .notSaved
                    return state
                }
                return
            }
            var cache = stateValue.with { $0.cache }
            if let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
                cache.settings = settings
            }
            cache.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
            saveCache(cache)
            updateState { state in
                var state = state
                state.cache = cache
                return state
            }
        }
    }

    let arguments = RelayCloudBrowserArguments(toggle: { value in
        put(CloudSettingsUpdate(enabled: value)) { settings in
            settings.enabled = value
            settings.setByPerson = true
        }
    }, selectTier: { tier in
        put(CloudSettingsUpdate(tier: tier)) { settings in
            settings.tier = tier
        }
    }, removeSite: { site in
        let kept = stateValue.with { $0.cache.settings.keptOnPhone }.filter { $0 != site }
        put(CloudSettingsUpdate(keptOnPhone: kept)) { settings in
            settings.keptOnPhone = kept
        }
    })

    // The status line follows the agent session (pages in the cloud, the service unreachable).
    let statusObservation = CloudHandoffStatusBoard.shared.observe { account, status in
        guard account == accountKey else {
            return
        }
        Queue.mainQueue().async {
            updateState { state in
                var state = state
                state.status = status
                return state
            }
        }
    }

    let signal = combineLatest(context.sharedContext.presentationData, statePromise.get())
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let texts = RelayCloudBrowserTexts(strings: presentationData.strings)
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(texts.title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: relayCloudBrowserEntries(state, texts: texts), style: .blocks)
        return (controllerState, (listState, arguments))
    }
    |> afterDisposed {
        actionsDisposable.dispose()
        statusObservation.cancel()
    }

    let controller = ItemListController(context: context, state: signal, tabBarItem: nil)
    return controller
}
