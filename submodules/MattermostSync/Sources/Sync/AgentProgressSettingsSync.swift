import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostSyncCore

/// Agent progress (docs/relay-agent-progress.md §5): the person's choices (Settings › Agent progress, kept in the
/// account's preferences) are applied when a progress post is drawn (`PageWriter`). A change re-renders the newest
/// messages of every chat, as a rich content change does.
extension MattermostAccountSync {
    func observeAgentProgressSettings() {
        let key = RelayAgentProgressPreferences.key
        let first = Atomic<Bool>(value: true)
        self.addDisposable((self.postbox.preferencesView(keys: [key])
        |> map { view -> RelayAgentProgressPreferences in
            return view.values[key]?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
        }
        |> distinctUntilChanged).start(next: { [weak self] preferences in
            if first.swap(false) {
                return
            }
            guard let self else {
                return
            }
            MMLog.log("agent progress: reasoning \(preferences.effectiveReasoningMode), after the answer \(preferences.keepAfterAnswer.map { $0 ? "kept" : "removed" } ?? "as the bot says"), details \(preferences.showDetails ?? true), live summary \(preferences.effectiveLiveSummary) every \(preferences.effectiveCadence) s")
            self.addTask(Task { [weak self] in
                await self?.rerenderRichContent(reason: "agent progress settings")
            })
        }))
    }
}
