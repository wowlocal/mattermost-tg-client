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
    case toggle(value: Bool, enabled: Bool)
    case info(String)
    case engineHeader
    case tier(CloudTier, title: String, checked: Bool, enabled: Bool)
    case engineInfo
    case status(String)
    case sitesHeader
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
        case let (.toggle(a1, a2), .toggle(b1, b2)):
            return a1 == b1 && a2 == b2
        case let (.info(a), .info(b)):
            return a == b
        case (.engineHeader, .engineHeader), (.engineInfo, .engineInfo), (.sitesHeader, .sitesHeader):
            return true
        case let (.tier(a1, a2, a3, a4), .tier(b1, b2, b3, b4)):
            return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.status(a), .status(b)):
            return a == b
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
        case let .toggle(value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Cloud browser", value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggle(value)
            })
        case let .info(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case .engineHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "ENGINE", sectionId: self.section)
        case let .tier(tier, title, checked, enabled):
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: title, style: .left, checked: checked, enabled: enabled, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectTier(tier)
            })
        case .engineInfo:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Automatic uses Standard, and Reliable for a site that did not stay signed in on Standard before."), sectionId: self.section)
        case let .status(line):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Status", label: line, sectionId: self.section, style: .blocks, disclosureStyle: .none, action: nil)
        case .sitesHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "SITES KEPT ON THE PHONE", sectionId: self.section)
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
    var error: String?
}

/// The paragraph of the design.
private let relayCloudBrowserParagraph = "When you close Relay, pages an agent is working on keep running in the cloud, and come back when you return. Your sign-ins for those sites are copied to the cloud browser while it holds the page."

private func relayCloudBrowserEntries(_ state: RelayCloudBrowserState) -> [RelayCloudBrowserEntry] {
    let config = state.cache.config
    let available = config?.available ?? false
    let allowed = config?.allowed ?? false
    let settings = state.cache.settings
    let usable = available && allowed
    var entries: [RelayCloudBrowserEntry] = []
    entries.append(.toggle(value: usable && settings.enabled, enabled: usable))
    var info = relayCloudBrowserParagraph
    if config == nil, state.loading {
        info += "\n\nChecking the server…"
    } else if !available {
        info += "\n\nNot available on this server."
    } else if !allowed {
        info += "\n\nNot enabled for your account."
    } else if settings.adminOn, !settings.setByPerson {
        info += "\n\nTurned on by your administrator."
    }
    if let error = state.error {
        info += "\n\n" + error
    }
    entries.append(.info(info))
    entries.append(.engineHeader)
    let titles: [CloudTier: String] = [.auto: "Automatic", .standard: "Standard", .reliable: "Reliable"]
    for tier in CloudTier.allCases {
        entries.append(.tier(tier, title: titles[tier] ?? tier.rawValue, checked: settings.tier == tier, enabled: usable && settings.enabled))
    }
    entries.append(.engineInfo)
    let on = usable && settings.enabled
    let status = state.status ?? CloudHandoffStatusBoard.Status(on: on)
    entries.append(.status(CloudStatusLine.text(on: on, unreachable: status.unreachable, cloudSites: on ? status.cloudSites : [])))
    entries.append(.sitesHeader)
    for (index, site) in settings.keptOnPhone.enumerated() {
        entries.append(.site(index: index, site: site))
    }
    entries.append(.sitesInfo(settings.keptOnPhone.isEmpty ? "None. Choose Keep on Phone on a task in the cloud to keep its site here." : "Pages of these sites never move to the cloud. Swipe to remove one."))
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
                    state.error = "The server could not be reached."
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
                    state.error = response?.status == 403 ? "Not enabled for your account." : "The setting could not be saved. Try again."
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
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text("Cloud browser"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: relayCloudBrowserEntries(state), style: .blocks)
        return (controllerState, (listState, arguments))
    }
    |> afterDisposed {
        actionsDisposable.dispose()
        statusObservation.cancel()
    }

    let controller = ItemListController(context: context, state: signal, tabBarItem: nil)
    return controller
}
