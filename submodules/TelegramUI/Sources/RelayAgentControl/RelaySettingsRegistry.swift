import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramCore
import AccountContext
import RelayBrowserKit
import PresentationDataUtils

// Agent control's settings registry (docs/relay-agent-control.md, "(a) Settings control"): every catalog id
// (RelayBrowserKit.RelaySettingsCatalog) with how this app reads it and changes it. A change goes through the same
// function the Settings row calls, so it applies live and persists exactly as a tap would.

/// The chat a per-chat setting is about (`{chat: <channel id | ~name | @user>, value}`).
struct RelaySettingsChat {
    let peerId: EnginePeer.Id
    let channelId: String
    let title: String
}

enum RelaySettingApplyResult: Equatable {
    /// Changed (and read back).
    case applied
    /// A destructive action the person confirmed in Telegram's own alert, and it ran.
    case confirmed
    /// The person declined Telegram's alert: nothing changed.
    case declined
    /// The agent cannot set it (needs the person: the passcode): the screen was opened on the row.
    case needsPerson
    case failed(String)
}

@MainActor
struct RelaySettingsEntry {
    let descriptor: RelaySettingDescriptor
    /// The current value: Bool, String (an option's value or text) or Int; nil for actions and pages, or unknown.
    let read: @MainActor (AccountContext, RelaySettingsChat?) async -> Any?
    /// Applies a checked value. Destructive entries present the screen's own confirmation and wait for the answer.
    let apply: @MainActor (AccountContext, RelaySettingInput, RelaySettingsChat?) async -> RelaySettingApplyResult
    /// Options known only at run time (the agent bots, the browsers installed); nil: the catalog's.
    var options: (@MainActor (AccountContext) async -> [RelaySettingOption])? = nil
    /// Whether the row exists on this device now (iPad-only rows, two accounts, the cloud browser's availability).
    var available: @MainActor (AccountContext) async -> Bool = { _ in true }
    /// The setting that disables the row now, as Settings disables it (Night Mode under auto-night); nil: enabled.
    var blockedBy: (@MainActor (AccountContext) async -> String?)? = nil
}

@MainActor
enum RelaySettingsRegistry {
    /// Every entry, in catalog order; an id the catalog has and this list lacks is reported as not available here.
    static var entries: [String: RelaySettingsEntry] = {
        var out: [String: RelaySettingsEntry] = [:]
        for entry in RelaySettingsEntries.all() + RelayChatSettingsEntries.all() {
            out[entry.descriptor.id] = entry
        }
        return out
    }()

    static func entry(_ id: String) -> RelaySettingsEntry? {
        return self.entries[id]
    }
}

// MARK: - Helpers for entries

/// Awaits the first value of a signal (the settings' own update and read signals).
func relayAwait<T>(_ signal: Signal<T, NoError>) async -> T? {
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let resumed = Atomic<Bool>(value: false)
        let disposable = MetaDisposable()
        disposable.set((signal |> take(1)).start(next: { value in
            if !resumed.swap(true) {
                continuation.resume(returning: value)
            }
        }, completed: {
            if !resumed.swap(true) {
                continuation.resume(returning: nil)
            }
        }))
    }
}

/// Runs an update signal (`update…Interactively`) to completion.
func relayRun(_ signal: Signal<Void, NoError>) async {
    let _ = await relayAwait(signal |> then(.single(Void())))
}

/// Telegram's own confirmation for a destructive action, on the current screen: «title / text / [Cancel] [action]».
/// True when the person chose the action.
@MainActor
func relayConfirm(_ context: AccountContext, title: String?, text: String, action: String) async -> Bool {
    let presentationData = context.sharedContext.currentPresentationData.with { $0 }
    return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        var resumed = false
        let finish: (Bool) -> Void = { value in
            if !resumed {
                resumed = true
                continuation.resume(returning: value)
            }
        }
        let alert = textAlertController(context: context, title: title, text: text, actions: [
            TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: { finish(false) }),
            TextAlertAction(type: .destructiveAction, title: action, action: { finish(true) }),
        ], dismissOnOutsideTap: false)
        context.sharedContext.mainWindow?.present(alert, on: .root)
    }
}
