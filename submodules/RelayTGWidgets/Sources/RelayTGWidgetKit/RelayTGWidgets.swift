import Foundation
import UIKit
import MessageWidget
import WidgetCoreValues

/// Relay's switches over Telegram's widget runtime (docs/relay-telegram-widgets.md, §1.2, §2). Main thread only.
public enum RelayTGWidgets {
    private static var bootstrapped = false
    private static var observers: [NSObjectProtocol] = []

    /// Once, before the first widget: QuickJS (Relay builds without `--define=wr_engine_jsc=1`, so a widget on JSC would
    /// fail to start), and the app's active state, which pauses every widget's frames and timers in the background.
    public static func bootstrap() {
        dispatchPrecondition(condition: .onQueue(.main))
        if RelayTGWidgets.bootstrapped {
            return
        }
        RelayTGWidgets.bootstrapped = true
        MessageWidgetEngine.debugOverride = .quickJS
        MessageWidgetApplicationState.shared.isActive = UIApplication.shared.applicationState != .background
        let center = NotificationCenter.default
        RelayTGWidgets.observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MessageWidgetApplicationState.shared.isActive = true
        })
        RelayTGWidgets.observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MessageWidgetApplicationState.shared.isActive = false
            RelayTGWidgetStorage.shared.flushAll()
            // Left cleanly: nothing booting crashed the app (a force-quit from the switcher comes after this).
            RelayTGWidgetSentinel.shared.noteCleanExit()
        })
        RelayTGWidgets.observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            RelayTGWidgetStorage.shared.flushAll()
            RelayTGWidgetSentinel.shared.noteCleanExit()
        })
    }

    /// The last host events (config reads, kill switch), for the DEBUG remote's `tgwidget do=state`.
    public private(set) static var debugNotes: [String] = []

    public static func note(_ text: String) {
        let stamp = String(format: "%.1f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 100000))
        RelayTGWidgets.debugNotes.append(stamp + " " + text)
        if RelayTGWidgets.debugNotes.count > 30 {
            RelayTGWidgets.debugNotes.removeFirst(RelayTGWidgets.debugNotes.count - 30)
        }
    }

    /// What a widget the sentinel turned off shows instead (§3.6), with a tap to try it again.
    public static var disabledAfterCrashLabel = "This widget was turned off after it crashed Relay. Tap to try again."

    /// The badge a stopped widget keeps over its last frame (sdk-v1 §5.7).
    public static var stoppedLabel = "Widget stopped"
    /// The longest text the runtime lets a widget hand the host (Mattermost's post limit).
    public static var maxMessageLength = 16383

    /// Telegram's in-app language code (`strings.baseLanguageCode`), set by the app (RelayInterfaceLanguage) as chat
    /// bubbles pass it; nil until then.
    public static var interfaceLanguage: String?

    /// The UI language as BCP 47 (sdk-v1 §2.9); a code the runtime cannot read becomes en-US there. Telegram's language,
    /// as the chat's widgets get; the device's first language only before the app has set it.
    public static var locale: String {
        if let language = RelayTGWidgets.interfaceLanguage, !language.isEmpty {
            return language
        }
        return Locale.preferredLanguages.first ?? "en-US"
    }
}
