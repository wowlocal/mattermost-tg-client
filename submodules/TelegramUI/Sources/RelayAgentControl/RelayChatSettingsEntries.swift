import Foundation
import SwiftSignalKit
import TelegramCore
import AccountContext
import MattermostSync
import MattermostSyncCore
import RelayBrowserKit

// Agent control's per-chat settings and the agent picker (docs/relay-agent-control.md, "(a)"): a chat's mute (the
// chat profile's Mute menu), its push level (Mute › Customize), its pin (the chat list's swipe), and which bot is the
// person's agent.

@MainActor
enum RelayChatSettingsEntries {
    static func all() -> [RelaySettingsEntry] {
        return [self.mute(), self.notifications(), self.pin(), self.agentBot()].compactMap { $0 }
    }

    /// PeerInfoScreenPerformButtonAction's mute presets (1 h, 8 h, 1 d, 7 d, forever, unmute):
    /// `engine.peers.updatePeerMuteSetting`; a timed mute ends on the server too (OperationConsumers, plugin
    /// `/v2/mute-until`).
    private static func mute() -> RelaySettingsEntry? {
        guard let d = RelaySettingsCatalog.descriptor("chat.mute") else {
            return nil
        }
        return RelaySettingsEntry(descriptor: d, read: { context, chat in
            guard let chat else {
                return nil
            }
            let settings = await relayAwait(context.engine.data.get(TelegramEngine.EngineData.Item.Peer.NotificationSettings(id: chat.peerId)))
            switch settings?.muteState {
            case let .muted(until)?:
                if until >= Int32.max - 1 {
                    return "forever"
                }
                if until <= Int32(Date().timeIntervalSince1970) {
                    return "off"
                }
                let formatter = ISO8601DateFormatter()
                formatter.timeZone = .current
                return "until " + formatter.string(from: Date(timeIntervalSince1970: TimeInterval(until)))
            default:
                return "off"
            }
        }, apply: { context, input, chat in
            guard let chat, case let .option(value) = input else {
                return .failed("bad_value")
            }
            let interval: Int32
            if let until = relayUntilDate(value) {
                // A read-back (`until <ISO>`): the same end again (Undo, and the skill's «set previous»).
                let left = Int32(until.timeIntervalSinceNow.rounded())
                guard left > 0 else {
                    await relayRun(context.engine.peers.updatePeerMuteSetting(peerId: chat.peerId, threadId: nil, muteInterval: 0))
                    return .applied
                }
                await relayRun(context.engine.peers.updatePeerMuteSetting(peerId: chat.peerId, threadId: nil, muteInterval: left))
                return .applied
            }
            switch value {
            case "1h": interval = 60 * 60
            case "8h": interval = 8 * 60 * 60
            case "1d": interval = 24 * 60 * 60
            case "7d": interval = 7 * 24 * 60 * 60
            case "forever": interval = Int32.max
            case "off": interval = 0
            #if DEBUG
            case "2m": interval = RelayAgentControl.shared.debugMuteSeconds
            #endif
            default: return .failed("bad_value")
            }
            await relayRun(context.engine.peers.updatePeerMuteSetting(peerId: chat.peerId, threadId: nil, muteInterval: interval))
            return .applied
        })
    }

    /// Mute › Customize (MattermostProfileControllers' channel screen): the channel member's push level.
    private static func notifications() -> RelaySettingsEntry? {
        guard let d = RelaySettingsCatalog.descriptor("chat.notifications") else {
            return nil
        }
        return RelaySettingsEntry(descriptor: d, read: { context, chat in
            guard let chat else {
                return nil
            }
            guard let prefs = await relayAwaitValue(MattermostProfile.channelNotificationPreferences(accountId: context.account.id, peerId: chat.peerId)) else {
                return nil
            }
            return prefs.push?.rawValue ?? "default"
        }, apply: { context, input, chat in
            guard let chat, case let .option(value) = input else {
                return .failed("bad_value")
            }
            guard var prefs = await relayAwaitValue(MattermostProfile.channelNotificationPreferences(accountId: context.account.id, peerId: chat.peerId)) else {
                return .failed("unreachable")
            }
            prefs.push = value == "default" ? nil : PushLevel(rawValue: value)
            if let error = await relayAwaitCompletion(MattermostProfile.setChannelNotificationPreferences(accountId: context.account.id, peerId: chat.peerId, prefs)) {
                return .failed("\(error)")
            }
            return .applied
        })
    }

    /// The chat list's pin (ChatContextMenus' toggle): `engine.peers.toggleItemPinned` in the root folder; Mattermost
    /// keeps it as the team's Favorites.
    private static func pin() -> RelaySettingsEntry? {
        guard let d = RelaySettingsCatalog.descriptor("chat.pin") else {
            return nil
        }
        func pinned(_ context: AccountContext, _ peerId: EnginePeer.Id) async -> Bool {
            let ids = await relayAwait(context.engine.peers.getPinnedItemIds(location: .group(.root))) ?? []
            return ids.contains(.peer(peerId))
        }
        return RelaySettingsEntry(descriptor: d, read: { context, chat in
            guard let chat else {
                return nil
            }
            return await pinned(context, chat.peerId)
        }, apply: { context, input, chat in
            guard let chat, case let .bool(value) = input else {
                return .failed("bad_value")
            }
            if await pinned(context, chat.peerId) == value {
                return .applied
            }
            let result = await relayAwait(context.engine.peers.toggleItemPinned(location: .group(.root), itemId: .peer(chat.peerId)))
            if case .limitExceeded? = result {
                return .failed("pin_limit")
            }
            return .applied
        })
    }

    /// Settings › Ход работы агентов › Агент: which bot DM is the person's agent (the sheet's conversation).
    private static func agentBot() -> RelaySettingsEntry? {
        guard let d = RelaySettingsCatalog.descriptor("relay.agent.bot") else {
            return nil
        }
        var entry = RelaySettingsEntry(descriptor: d, read: { context, _ in
            return RelayAgentSheetHost.agentBot(context: context)?.botUserId
        }, apply: { context, input, _ in
            guard case let .option(value) = input else {
                return .failed("bad_value")
            }
            let bots = MattermostSync.agentBotChats(accountId: context.account.id)
            guard let bot = bots.first(where: { $0.botUserId == value || $0.title.lowercased() == value.lowercased() }) else {
                return .failed("bad_value")
            }
            UserDefaults.standard.set(bot.botUserId, forKey: RelayAgentSheetHost.botKey(context))
            RelayAgentSheetHost.shared.refreshTabBarButton(context: context)
            return .applied
        })
        entry.options = { context in
            return MattermostSync.agentBotChats(accountId: context.account.id).map { RelaySettingOption($0.botUserId, $0.title, $0.title) }
        }
        return entry
    }
}

/// The first value of a signal that can fail (nil on error or no value).
func relayAwaitValue<T, E>(_ signal: Signal<T, E>) async -> T? {
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let resumed = Atomic<Bool>(value: false)
        let _ = (signal |> take(1)).start(next: { value in
            if !resumed.swap(true) {
                continuation.resume(returning: value)
            }
        }, error: { _ in
            if !resumed.swap(true) {
                continuation.resume(returning: nil)
            }
        }, completed: {
            if !resumed.swap(true) {
                continuation.resume(returning: nil)
            }
        })
    }
}

/// Runs a signal that only completes or fails: nil when it completed, the error otherwise.
func relayAwaitCompletion<E>(_ signal: Signal<Never, E>) async -> E? {
    return await withCheckedContinuation { (continuation: CheckedContinuation<E?, Never>) in
        let resumed = Atomic<Bool>(value: false)
        let _ = signal.start(error: { error in
            if !resumed.swap(true) {
                continuation.resume(returning: error)
            }
        }, completed: {
            if !resumed.swap(true) {
                continuation.resume(returning: nil)
            }
        })
    }
}

/// «until 2026-12-15T13:18:44+01:00» → the date (the timed values' read-back form).
func relayUntilDate(_ value: String) -> Date? {
    guard value.hasPrefix("until ") else {
        return nil
    }
    return ISO8601DateFormatter().date(from: String(value.dropFirst("until ".count)))
}

/// The read-back form of an end: «until <ISO 8601, the device's zone>».
func relayUntilValue(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    return "until " + formatter.string(from: date)
}
