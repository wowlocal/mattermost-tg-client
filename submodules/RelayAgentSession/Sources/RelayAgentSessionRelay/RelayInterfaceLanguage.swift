import Foundation
import SwiftSignalKit
import TelegramPresentationData
import MattermostSyncCore
import RelayAgentSession
import RelayAppsCore
import RelayBrowserKit
import RelayTGWidgetKit

/// The one place Relay's own words learn the interface language: Telegram's in-app language (Settings ▸ Language,
/// `strings.baseLanguageCode`, so a custom or bundled pack counts as its base language), never the device's.
/// Every word Relay makes follows it, as Telegram's own do, so a screen never mixes languages (pipeline CHAT-001, the
/// Hub's H7, QA B16). The rule is `RelayAppsStrings.language(code:)`: "ru", "ru-…", "ru_…" are Russian, the rest
/// English. Before rc-1 the browser, the Hub's menus and bot topics each watched Telegram's strings on their own,
/// with two different rules.
public enum RelayInterfaceLanguage {
    private static var disposable: Disposable?

    /// Watches Telegram's language (the root controller calls this once per account; every account shares the same
    /// presentation data, so the latest watcher is as good as any).
    public static func observe(_ presentationData: Signal<PresentationData, NoError>) {
        self.disposable?.dispose()
        self.disposable = (presentationData
        |> map { $0.strings.baseLanguageCode }
        |> distinctUntilChanged
        |> deliverOnMainQueue).startStrict(next: { code in
            MainActor.assumeIsolated {
                RelayInterfaceLanguage.apply(code: code)
            }
        })
    }

    /// Sets every sink of Relay's words: the browser and its notifications, the progress block, the Hub/Apps/drawer,
    /// bot topics' placeholders.
    @MainActor
    public static func apply(code: String?) {
        let language = RelayAppsStrings.language(code: code)
        RelayAppsStrings.language = language
        let agent: AgentLanguage = language == .ru ? .ru : .en
        AgentBrowserSession.telegramLanguage = agent
        RelayProgressProps.uiLanguage = agent.rawValue
        BotTopics.interfaceIsRussian = language == .ru
        let words = RelayAppsStrings(language)
        RelayTGWidgets.interfaceLanguage = code
        RelayTGWidgets.stoppedLabel = words.widgetStopped
        RelayTGWidgets.disabledAfterCrashLabel = words.widgetDisabledAfterCrash
        ServiceAction.interfaceIsRussian = language == .ru
    }
}
