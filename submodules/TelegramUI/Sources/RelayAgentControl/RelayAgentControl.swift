import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import UndoUI
import MattermostSync
import MattermostSyncCore
import RelayBrowserKit
import MattermostUI
import SettingsUI
import BrowserUI

// Agent control (docs/relay-agent-control.md): the person's agent reads and changes Relay's settings, asks which screen
// they are on, and takes them to a screen. The plugin's `ui_*` commands arrive through the agent session
// (RelayAgentBrowserCoordinator.agentControl → MattermostUIHooks.agentControl) and run here, on the main actor.

@MainActor
final class RelayAgentControl {
    static let shared = RelayAgentControl()

    /// The authorized app on screen (its root controller and in-app notification container).
    weak var app: AuthorizedApplicationContext?
    /// Debug remote: toasts and banners wait for a tap (tests never race a 5 s timer).
    var holdOverlays = false
    /// Debug remote: what `chat.mute` `2m` means, in seconds.
    var debugMuteSeconds: Int32 = 120
    /// The last commands, for the debug state.
    var debugLog: [String] = []
    /// The change toast on screen (a second change in its life updates it: one toast per turn).
    private weak var changeToast: UndoOverlayController?
    private var changeToastUndo: [() async -> Void] = []
    private var changeToastCount = 0
    private var changeToastPending = false
    private var changeToastText = ""

    static func install(app: AuthorizedApplicationContext) {
        RelayAgentControl.shared.app = app
        RelayInterruption.shared.start(app: app)
        RelayAgentSheetHost.installProviders()
        // The bot list fills in with the sync: the button comes once the agent's DM is known (retried until it is),
        // and the sheet's bar comes back if it was minimized at exit.
        RelayAgentSheetHost.shared.installTabBarButtonWhenReady(context: app.context, app: app)
        // The floating otter on every screen (docs/relay-otter.md).
        RelayOtter.shared.install(app: app)
        // Settings › Ход работы агентов › Агент: the page with the otter's switch is reachable by hand too.
        relayAgentSettingsPageFactory = { context in
            return MainActor.assumeIsolated {
                return relayAgentSettingsController(context: context)
            }
        }
        relayInstallAgentModelShortcuts()
        MattermostUIHooks.agentControl = { context, request in
            return await RelayAgentControl.shared.run(context: context, request: request)
        }
        #if DEBUG
        if !RelayAgentControl.debugInstalled {
            RelayAgentControl.debugInstalled = true
            let previous = MattermostDebugChatCommands.handler
            MattermostDebugChatCommands.handler = { action, command, completion in
                if action == "agent-control", let context = RelayAgentControl.shared.app?.context {
                    MainActor.assumeIsolated {
                        relayAgentControlDebug(context: context, command: command, completion: completion)
                    }
                    return true
                }
                if action == "otter" {
                    // `otter do=state|place|mood|reset` (setup only; docs/relay-otter.md, Testability).
                    MainActor.assumeIsolated {
                        RelayOtter.shared.debug(command: command, completion: completion)
                    }
                    return true
                }
                return previous?(action, command, completion) ?? false
            }
        }
        #endif
    }

    #if DEBUG
    static var debugInstalled = false
    #endif

    func run(context: AccountContext, request: RelayAgentControlRequest) async -> [String: Any] {
        self.debugLog.append("\(request.action) \(request.id.prefix(8))")
        if self.debugLog.count > 30 {
            self.debugLog.removeFirst(self.debugLog.count - 30)
        }
        let result: [String: Any]
        switch request.action {
        case "ui_settings_list":
            result = await self.list(context, request)
        case "ui_settings_get":
            result = await self.get(context, request)
        case "ui_settings_set":
            result = await self.set(context, request)
        case "ui_screen":
            var screen = RelayScreenDescriptor.describe(context: context, app: self.app)
            screen["ok"] = true
            screen["outcome"] = "screen"
            result = screen
        case "ui_navigate":
            result = await RelayRouteExecutor.shared.navigate(context: context, app: self.app, request: request)
        default:
            result = ["ok": false, "error": "unknown_action", "outcome": "this client does not know \(request.action)"]
        }
        self.debugLog.append("→ \(result["error"] as? String ?? (result["outcome"] as? String ?? "ok"))")
        return result
    }

    /// A tab's root is on screen (its floating tab bar too): toasts sit above the bar, as Telegram's chat-list toasts do.
    static func tabBarVisible(_ app: AuthorizedApplicationContext?) -> Bool {
        guard let root = app?.rootController else {
            return false
        }
        return root.viewControllers.count <= 1
    }

    /// Screens whose bottom controls are not part of their layout's insets.
    static func hasOwnBottomControls(_ controller: ViewController) -> Bool {
        return controller is TextSizeSelectionController
    }

    /// Where a toast goes on a screen in front: over Text Size's controls at the top (they fill its bottom); over the
    /// browser above its bottom bar (‹ · address · ⧉ · ⋯, Telegram's toolbar, the keyboard the bar rides on), as over
    /// the tab bar and the composer (AGEN-018); elsewhere above the bottom of the screen's layout.
    static func placement(on host: ViewController) -> RelayToastPlacement {
        if RelayAgentControl.hasOwnBottomControls(host) {
            return RelayToastPlacement(elevated: false, position: .top)
        }
        if let browser = host as? BrowserScreen {
            let inset = browser.relayOverlayBottomInset
            RelayAgentControl.shared.debugLog.append("toast over the browser: +\(Int(inset)) pt (layout \(Int(browser.currentlyAppliedLayout?.intrinsicInsets.bottom ?? -1)), safe \(Int(browser.currentlyAppliedLayout?.safeInsets.bottom ?? -1)), h \(Int(browser.currentlyAppliedLayout?.size.height ?? -1)))")
            return RelayToastPlacement(elevated: false, position: .bottom, bottomInset: inset > 0.0 ? inset : nil)
        }
        return RelayToastPlacement(elevated: false, position: .bottom)
    }

    /// A live agent toast and the screen it is on. A toast stays on its screen, so after a jump (a tab switch, a pushed
    /// chat) or the sheet going into the bar it would sit hidden, holding the change toast's slot with an Undo nobody
    /// sees: such toasts move to the screen in front (review fixes).
    private final class LiveToast {
        weak var toast: UndoOverlayController?
        weak var host: ViewController?
        let make: (RelayToastPlacement) -> UndoOverlayController
        init(toast: UndoOverlayController, host: ViewController?, make: @escaping (RelayToastPlacement) -> UndoOverlayController) {
            self.toast = toast
            self.host = host
            self.make = make
        }
    }
    private var liveToasts: [LiveToast] = []

    /// A toast of agent control is on screen (the floating otter keeps above it; docs/relay-otter.md).
    var hasVisibleToast: Bool {
        return self.liveToasts.contains(where: { $0.toast?.view.window != nil }) || self.changeToast?.view.window != nil
    }

    /// Agent control's toasts sit where Telegram's own do (rc-2 UX, AGEN-001/002): presented in the visible screen's own
    /// context (`.current`, not elevated), whose layout already ends above the chat's input panel, the tab bar and
    /// Telegram's minimized bar — as ChatController's «Copied» and ChatListController's toasts. A screen that is not
    /// on screen (none yet) falls back to the global overlay, elevated over the tab bar when it shows.
    @MainActor
    func presentToast(context: AccountContext, followSheet: Bool = true, _ make: @escaping (_ placement: RelayToastPlacement) -> UndoOverlayController) {
        if let host = RelayScreenDescriptor.visibleControllers(app: self.app).first, host.isViewLoaded, host.view.window != nil {
            // A screen with its own bottom controls outside its layout (Text Size's switch, slider and Cancel/Apply:
            // the toast goes to the top, as Telegram's over its editors, so it covers none of them, rc-2 QA AGEN-009;
            // the browser's bar: above it, AGEN-018).
            let toast = make(RelayAgentControl.placement(on: host))
            host.present(toast, in: .current)
            if followSheet {
                self.liveToasts.removeAll(where: { $0.toast == nil })
                self.liveToasts.append(LiveToast(toast: toast, host: host, make: make))
            }
        } else {
            context.sharedContext.presentGlobalController(make(RelayToastPlacement(elevated: RelayAgentControl.tabBarVisible(self.app), position: .bottom)), nil)
        }
    }

    /// The sheet is going into the bar: its live toasts come up again on the screen in front once it has gone.
    @MainActor
    func sheetWillMinimize(context: AccountContext) {
        Task { @MainActor in
            // Once the sheet is in the bar and the screen in front has settled (a jump may be pushing a chat).
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self.settledFront()
            self.moveHiddenToasts(context: context)
        }
    }

    /// Live toasts whose screen is no longer in front come up again (same content, same actions) on the one that is.
    @MainActor
    func moveHiddenToasts(context: AccountContext) {
        self.liveToasts.removeAll(where: { $0.toast == nil })
        guard let front = RelayScreenDescriptor.visibleControllers(app: self.app).first else {
            return
        }
        let moving = self.liveToasts.filter { $0.host !== front }
        self.liveToasts.removeAll(where: { item in moving.contains(where: { $0 === item }) })
        for item in moving {
            guard let old = item.toast, old.view.window != nil || item.host?.view.window == nil else {
                continue
            }
            // A change toast whose Undo was used is going away: not brought back with nothing to undo.
            if old === self.changeToast && self.changeToastUndo.isEmpty {
                continue
            }
            let make = item.make
            let content = old.content
            old.dismiss()
            var made: UndoOverlayController?
            self.presentToast(context: context) { placement in
                let toast = make(placement)
                made = toast
                return toast
            }
            // The batch title as it was («· изменено настроек: 2»), once the new toast is up.
            made?.content = content
        }
    }

    /// After a jump: the screen in front once it has settled (a chat is pushed after its peer is looked up), so a
    /// toast is not presented on a screen about to be covered (review fix: «Вернуться» landed under the chat).
    @MainActor
    func settledFront() async {
        var last: ViewController?
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            let front = RelayScreenDescriptor.visibleControllers(app: self.app).first
            if front !== last {
                last = front
                stableSince = Date()
            } else if let front, front.isViewLoaded, front.view.window != nil, Date().timeIntervalSince(stableSince) >= 0.35 {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: Language

    static func lang(_ context: AccountContext) -> String {
        let code = context.sharedContext.currentPresentationData.with { $0 }.strings.baseLanguageCode
        return code.lowercased().hasPrefix("ru") ? "ru" : "en"
    }

    // MARK: Settings

    private func describe(_ context: AccountContext, _ entry: RelaySettingsEntry, chat: RelaySettingsChat?, lang: String, withValue: Bool) async -> [String: Any] {
        let d = entry.descriptor
        var out: [String: Any] = ["id": d.id, "section": d.section, "title": d.title(lang),
                                  "path": RelaySettingsCatalog.path(d, lang: lang), "type": d.kind.rawValue,
                                  "scope": d.scope.rawValue, "settable": d.settable && !d.destructive,
                                  "page": d.page]
        if d.destructive {
            out["destructive"] = true
        }
        if d.perChat {
            out["per_chat"] = true
        }
        let options = await entry.options?(context) ?? d.options
        if !options.isEmpty {
            out["values"] = options.map { ["value": $0.value, "title": $0.title(lang)] }
        }
        if let range = d.range {
            out["range"] = ["min": range.lowerBound, "max": range.upperBound]
        }
        if let blocked = await entry.blockedBy?(context) {
            out["enabled"] = false
            out["blocked_by"] = blocked
        }
        if withValue && (!d.perChat || chat != nil), d.kind != .action, d.kind != .page, let value = await entry.read(context, chat) {
            out["value"] = value
            out["value_title"] = d.valueTitle(value, lang: lang)
        }
        return out
    }

    private func list(_ context: AccountContext, _ request: RelayAgentControlRequest) async -> [String: Any] {
        let lang = RelayAgentControl.lang(context)
        let query = (request.args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let section = request.args["section"] as? String ?? ""
        var settings: [[String: Any]] = []
        for d in RelaySettingsCatalog.all {
            guard let entry = RelaySettingsRegistry.entry(d.id), await entry.available(context) else {
                continue
            }
            if !section.isEmpty && d.section != section {
                continue
            }
            if !query.isEmpty && !d.matches(query) {
                continue
            }
            settings.append(await self.describe(context, entry, chat: nil, lang: lang, withValue: true))
        }
        var pages: [[String: Any]] = []
        if section.isEmpty || section == "pages" {
            for page in RelaySettingsCatalog.pages where query.isEmpty || (page.ru + " " + page.en + " " + page.id).lowercased().contains(query.lowercased()) {
                pages.append(["id": page.id, "title": lang == "ru" ? page.ru : page.en])
            }
        }
        return ["ok": true, "outcome": "listed", "settings": settings, "pages": pages, "lang": lang]
    }

    private func resolveChat(_ context: AccountContext, _ request: RelayAgentControlRequest) -> (RelaySettingsChat?, [String: Any]?) {
        guard let reference = request.args["chat"] as? String, !reference.isEmpty else {
            return (nil, nil)
        }
        let found = MattermostSync.agentChats(accountId: context.account.id, reference: reference)
        if found.isEmpty {
            return (nil, ["ok": false, "error": "not_found", "outcome": "no chat «\(reference)» here"])
        }
        if found.count > 1 {
            let candidates = found.prefix(5).map { ["title": $0.title, "channel": $0.channelId, "handle": $0.handle, "team": $0.teamName ?? ""] }
            return (nil, ["ok": false, "error": "ambiguous", "outcome": "several chats match «\(reference)»", "candidates": Array(candidates)])
        }
        let chat = found[0]
        return (RelaySettingsChat(peerId: chat.peerId, channelId: chat.channelId, title: chat.title), nil)
    }

    private func get(_ context: AccountContext, _ request: RelayAgentControlRequest) async -> [String: Any] {
        let lang = RelayAgentControl.lang(context)
        let (chat, problem) = self.resolveChat(context, request)
        if let problem {
            return problem
        }
        let ids = (request.args["ids"] as? [Any] ?? []).compactMap { $0 as? String }
        var values: [[String: Any]] = []
        var unknown: [String] = []
        for id in ids {
            guard let entry = RelaySettingsRegistry.entry(id), await entry.available(context) else {
                unknown.append(id)
                continue
            }
            if entry.descriptor.perChat && chat == nil {
                values.append(["id": id, "error": "chat_required"])
                continue
            }
            values.append(await self.describe(context, entry, chat: chat, lang: lang, withValue: true))
        }
        var out: [String: Any] = ["ok": true, "outcome": "read", "settings": values]
        if !unknown.isEmpty {
            out["unknown"] = unknown
        }
        if let chat {
            out["chat"] = ["title": chat.title, "channel": chat.channelId]
        }
        return out
    }

    /// `larger` / `smaller` for ordered settings: the next option (or ± one step) from the current value.
    private func relative(_ d: RelaySettingDescriptor, _ raw: Any?, current: Any?) -> Any? {
        guard let word = (raw as? String)?.lowercased(), ["larger", "smaller", "больше", "меньше", "крупнее", "мельче"].contains(word) else {
            return raw
        }
        let up = ["larger", "больше", "крупнее"].contains(word)
        switch d.kind {
        case .int:
            let step = d.id == "appearance.message_corners" ? 2 : 1
            let now = (current as? Int) ?? (current as? NSNumber)?.intValue ?? d.range?.lowerBound ?? 0
            let next = now + (up ? step : -step)
            if let range = d.range {
                return min(max(next, range.lowerBound), range.upperBound)
            }
            return next
        case .enumeration:
            let ordered = d.options.map(\.value).filter { $0 != "system" && $0 != "off" && $0 != "default" }
            let now = (current as? String).flatMap { ordered.firstIndex(of: $0) } ?? ordered.firstIndex(of: "regular") ?? 0
            let next = min(max(now + (up ? 1 : -1), 0), ordered.count - 1)
            return ordered.isEmpty ? raw : ordered[next]
        default:
            return raw
        }
    }

    private func input(from value: Any, _ d: RelaySettingDescriptor) -> RelaySettingInput? {
        switch value {
        case let b as Bool: return d.kind == .bool ? .bool(b) : nil
        case let i as Int: return .int(i)
        case let n as NSNumber: return d.kind == .bool ? .bool(n.boolValue) : .int(n.intValue)
        case let s as String: return d.kind == .string ? .string(s) : .option(s)
        default: return nil
        }
    }

    private func set(_ context: AccountContext, _ request: RelayAgentControlRequest) async -> [String: Any] {
        let lang = RelayAgentControl.lang(context)
        let id = request.args["id"] as? String ?? ""
        guard let entry = RelaySettingsRegistry.entry(id), await entry.available(context) else {
            return ["ok": false, "error": "unknown_setting", "outcome": "no setting \(id) on this device"]
        }
        let d = entry.descriptor
        let (chat, problem) = self.resolveChat(context, request)
        if let problem {
            return problem
        }
        if d.perChat && chat == nil {
            return ["ok": false, "error": "chat_required", "outcome": "\(id) needs chat"]
        }
        if d.destructive || !d.settable {
            // Irreversible, or the person's own (the passcode): open the row; their tap brings Telegram's confirm.
            return await self.handToPerson(context, request, d, lang: lang)
        }
        if let blocked = await entry.blockedBy?(context) {
            return ["ok": false, "error": "blocked_by", "blocked_by": blocked, "outcome": "the row is disabled while \(blocked) holds it"]
        }
        let previous = await entry.read(context, chat)
        let raw = self.relative(d, request.args["value"], current: previous)
        #if DEBUG
        if d.id == "chat.mute", raw as? String == "2m" {
            // The debug remote's short timed mute (AC-SET-F5).
            return await self.finishSet(context, request, entry, chat: chat, input: .option("2m"), previous: previous, lang: lang)
        }
        #endif
        if let text = raw as? String, (d.id == "chat.mute" || d.id == "account.dnd"), relayUntilDate(text) != nil || (d.id == "account.dnd" && text == "on") {
            // The read-back of a timed value, set again as it was.
            return await self.finishSet(context, request, entry, chat: chat, input: .option(text), previous: previous, lang: lang)
        }
        let input: RelaySettingInput
        switch d.coerce(raw) {
        case let .success(value):
            input = value
        case let .failure(error):
            var out: [String: Any] = ["ok": false, "error": "bad_value"]
            if case let .badValue(allowed) = error {
                out["outcome"] = "allowed: \(allowed)"
                out["values"] = d.options.map(\.value)
            } else {
                out["error"] = "needs_person"
                out["outcome"] = "not settable here"
            }
            return out
        }
        return await self.finishSet(context, request, entry, chat: chat, input: input, previous: previous, lang: lang)
    }

    private func finishSet(_ context: AccountContext, _ request: RelayAgentControlRequest, _ entry: RelaySettingsEntry, chat: RelaySettingsChat?, input: RelaySettingInput, previous: Any?, lang: String) async -> [String: Any] {
        let d = entry.descriptor
        let id = d.id
        var result: [String: Any] = ["id": id, "title": d.title(lang), "path": RelaySettingsCatalog.path(d, lang: lang),
                                     "value": input.json, "value_title": d.valueTitle(input.json, lang: lang)]
        if let previous {
            result["previous"] = previous
            result["previous_title"] = d.valueTitle(previous, lang: lang)
        }
        if let chat {
            result["chat"] = ["title": chat.title, "channel": chat.channelId]
        }
        if let previous, self.same(previous, input.json) {
            result["ok"] = true
            result["unchanged"] = true
            result["outcome"] = "unchanged"
            result["toast"] = false
            return result
        }
        switch await entry.apply(context, input, chat) {
        case .applied, .confirmed:
            break
        case .declined:
            return ["ok": false, "error": "declined", "outcome": "the person declined"]
        case .needsPerson:
            return await self.handToPerson(context, request, d, lang: lang)
        case let .failed(reason):
            if reason.hasPrefix("row_disabled") {
                // «row_disabled:<setting id>: why»: the setting that holds the row, which the agent can change.
                let parts = reason.split(separator: ":", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 3, RelaySettingsCatalog.descriptor(parts[1]) != nil {
                    return ["ok": false, "error": "blocked_by", "blocked_by": parts[1], "outcome": parts[2]]
                }
                return ["ok": false, "error": "failed", "outcome": parts.last ?? reason]
            }
            return ["ok": false, "error": "failed", "outcome": reason]
        }
        if let after = await entry.read(context, chat) {
            result["value"] = after
            result["value_title"] = d.valueTitle(after, lang: lang)
        }
        let showsToast = !RelayScreenDescriptor.isLookingAtAgent(context: context, app: self.app, botUserId: request.botUserId)
        result["toast"] = showsToast
        if showsToast {
            let undo: () async -> Void = { [weak self] in
                guard let self, let previous, let back = self.input(from: previous, d) else {
                    return
                }
                switch await entry.apply(context, back, chat) {
                case .applied, .confirmed:
                    break
                default:
                    // Telegram's error toast: the change stays.
                    self.showUndoFailed(context: context, title: d.title(lang), lang: lang)
                }
            }
            let subject = chat.map { "\($0.title) → " } ?? "\(d.title(lang)) → "
            // What was asked for, in the row's words («Без звука на 1 час»), not a raw read-back.
            let asked = d.option((input.json as? String) ?? "").map { $0.title(lang) } ?? d.valueTitle(result["value"], lang: lang)
            self.showChangeToast(context: context, botUserId: request.botUserId, botName: request.botDisplayName,
                                 text: subject + asked, lang: lang, undo: undo,
                                 show: { [weak self] in
                                     guard let self else { return }
                                     Task { @MainActor in
                                         let _ = await RelayRouteExecutor.shared.openSetting(context: context, app: self.app, descriptor: d)
                                     }
                                 })
        }
        result["ok"] = true
        result["outcome"] = "changed"
        return result
    }

    private func showUndoFailed(context: AccountContext, title: String, lang: String) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let text = lang == "ru" ? "Не удалось отменить: \(title)" : "Couldn't undo: \(title)"
        self.presentToast(context: context) { placement in
            UndoOverlayController(presentationData: presentationData, content: .info(title: nil, text: text, timeout: nil, customUndoText: nil), elevatedLayout: placement.elevated, position: placement.position, appearance: placement.appearance, action: { _ in return false })
        }
    }

    /// The person's to do: their row opens, as a navigation does (a banner while they type, record or call).
    private func handToPerson(_ context: AccountContext, _ request: RelayAgentControlRequest, _ d: RelaySettingDescriptor, lang: String) async -> [String: Any] {
        let path = RelaySettingsCatalog.path(d, lang: lang)
        let went = await RelayRouteExecutor.shared.go(context: context, app: self.app, request: request,
                                                      route: RelayRoute(to: .settings, fields: ["setting": d.id]))
        var out: [String: Any] = ["ok": false, "error": "needs_person", "path": path,
                                  "outcome": (went["outcome"] as? String) == "banner" ? "offered \(path) to the person (banner)" : "opened \(path) for the person"]
        out["opened"] = went["outcome"]
        if let busy = went["busy"] {
            out["busy"] = busy
        }
        return out
    }

    private func same(_ a: Any, _ b: Any) -> Bool {
        switch (a, b) {
        case let (x as Bool, y as Bool): return x == y
        case let (x as String, y as String): return x == y
        case let (x as Int, y as Int): return x == y
        case let (x as NSNumber, y as NSNumber): return x == y
        default: return false
        }
    }

    // MARK: Toasts

    func botPeer(_ context: AccountContext, botUserId: String) async -> EnginePeer? {
        guard let peerId = MattermostSync.relayCallPeerId(accountId: context.account.id, userId: botUserId) else {
            return nil
        }
        return await relayAwait(context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))) ?? nil
    }

    /// «Виталик: Ночной режим → Вкл · Отменить». A second change while it is up updates it («Виталик · изменено
    /// настроек: 2»), and its Undo reverts all of them.
    private func showChangeToast(context: AccountContext, botUserId: String, botName: String, text: String, lang: String,
                                 undo: @escaping () async -> Void, show: @escaping () -> Void) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let undoTitle = lang == "ru" ? "Отменить" : "Undo"
        // Russian without a gendered verb for a bot (rc-2 UX AGEN-008): «Agent Browser» / «Изменено настроек: 2».
        func batchTitle(_ count: Int) -> String {
            if count <= 1 {
                return lang == "ru" ? botName : "\(botName) changed"
            }
            if lang == "ru" {
                return "\(botName) · изменено настроек: \(count)"
            }
            return "\(botName) changed \(count) settings"
        }
        if self.changeToast != nil || self.changeToastPending {
            // The same turn's toast (one per turn): its Undo undoes them all.
            self.changeToastUndo.append(undo)
            self.changeToastCount += 1
            self.changeToastText = text
            if let toast = self.changeToast, case let .peers(context, peers, _, _, _) = toast.content {
                toast.content = .peers(context: context, peers: peers, title: batchTitle(self.changeToastCount), text: text, customUndoText: undoTitle)
            }
            return
        }
        self.changeToastUndo = [undo]
        self.changeToastCount = 1
        self.changeToastText = text
        self.changeToastPending = true
        Task { @MainActor in
            let peer = await self.botPeer(context, botUserId: botUserId)
            self.changeToastPending = false
            let title = batchTitle(self.changeToastCount)
            let text = self.changeToastText
            let content: UndoOverlayContent
            if let peer {
                content = .peers(context: context, peers: [peer], title: title, text: text, customUndoText: undoTitle)
            } else {
                content = .info(title: title, text: text, timeout: nil, customUndoText: undoTitle)
            }
            self.presentToast(context: context) { placement in
            let toast = UndoOverlayController(presentationData: presentationData, content: content, elevatedLayout: placement.elevated, position: placement.position, appearance: placement.appearance, action: { action in
                switch action {
                case .undo:
                    let undos = self.changeToastUndo
                    self.changeToastUndo = []
                    Task { @MainActor in
                        for undo in undos.reversed() {
                            await undo()
                        }
                    }
                    return true
                case .info:
                    show()
                    return true
                case .commit:
                    return false
                }
            }, additionalView: self.holdOverlays ? { RelayHoldView() } : nil)
            toast.tag = "relay-agent-toast"
            self.changeToast = toast
            return toast
            }
        }
    }

    /// «Виталик: Town Square · Вернуться» after a jump that switched tabs.
    func showReturnToast(context: AccountContext, botUserId: String, botName: String, target: String, back: @escaping () -> Void) {
        let lang = RelayAgentControl.lang(context)
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        Task { @MainActor in
            if self.changeToast != nil {
                // Undo wins the slot (decision 6).
                return
            }
            let peer = await self.botPeer(context, botUserId: botUserId)
            await self.settledFront()
            // The same turn's change toast, left on the screen the jump hid, comes along (Undo wins the slot, decision
            // 6: so it must be the one the person sees, review fix).
            self.moveHiddenToasts(context: context)
            if self.changeToast != nil {
                return
            }
            let title = lang == "ru" ? botName : "\(botName) opened"
            let action = lang == "ru" ? "Вернуться" : "Go Back"
            let content: UndoOverlayContent = peer.map { .peers(context: context, peers: [$0], title: title, text: target, customUndoText: action) }
                ?? .info(title: title, text: target, timeout: nil, customUndoText: action)
            self.presentToast(context: context) { placement in
            let toast = UndoOverlayController(presentationData: presentationData, content: content, elevatedLayout: placement.elevated, position: placement.position, appearance: placement.appearance, action: { action in
                if case .undo = action {
                    back()
                    return true
                }
                return false
            }, additionalView: self.holdOverlays ? { RelayHoldView() } : nil)
            toast.tag = "relay-agent-back-toast"
            return toast
            }
        }
    }
}

/// Debug remote's hold: an empty extra view that switches the toast's timer off (UndoOverlay's own hook).
final class RelayHoldView: UIView, UndoOverlayControllerAdditionalView {
    var interaction: UndoOverlayControllerAdditionalViewInteraction? {
        didSet {
            self.interaction?.disableTimeout()
        }
    }

    func update(size: CGSize, transition: ContainedViewLayoutTransition) {
    }
}

/// Where an agent toast goes on its screen.
struct RelayToastPlacement {
    let elevated: Bool
    let position: UndoOverlayController.Position
    /// Above the screen's own bottom controls that its layout does not inset (the browser's bar, AGEN-018).
    var bottomInset: CGFloat? = nil

    var appearance: UndoOverlayController.Appearance? {
        return self.bottomInset.map { UndoOverlayController.Appearance(bottomInset: $0) }
    }
}
