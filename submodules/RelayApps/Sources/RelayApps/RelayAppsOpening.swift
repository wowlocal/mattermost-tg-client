import Foundation
import UIKit
import Display
import TelegramCore
import TelegramPresentationData
import AccountContext
import RelayAppsCore

/// Opening an app from outside the Apps tab (docs/relay-nav-activity-hub.md §3, §4): the launcher menu's rows and a
/// chat's Apps pill. Per the app's open mode (`manager.openMode`): the expand-in-place card over the chat
/// (`RelayAppCardPresenter`, growing out of the pill), or `RelayAppScreen` pushed full screen.
public enum RelayAppsOpening {
    /// Opens `appId` (at `path`). `over`: the chat controller a card goes over (nil: full screen); `sourceView`: what
    /// the card grows out of. `icon`: opened as the app (true) or from one of its widgets (false), for the open mode.
    @MainActor
    public static func open(context: AccountContext, appId: String, path: String? = nil, icon: Bool = true, over controller: ViewController?, sourceView: UIView?, navigationController: NavigationController?) {
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        guard manager.app(appId) != nil else {
            return
        }
        let recents = RelayAppsRecents.recents(for: manager)
        recents.noteApp(appId)
        if let controller, controller.isViewLoaded, manager.openMode(appId, icon: icon) == .expand {
            controller.view.endEditing(true)
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let theme = RelayAppsTheme(presentationTheme: presentationData.theme)
            let cardHost = RelayAppsCardHost(context: context, controller: controller, navigationController: navigationController)
            let presented = RelayAppCardPresenter.present(manager: manager, appId: appId, path: path, theme: theme, container: controller.view, sourceView: sourceView, layout: { [weak controller] size in
                // The controller's own layout, as the Apps tab reads it: under its navigation bar, above what covers
                // its bottom (a floating tab bar's inset over Chats or Activity; the home indicator in a chat).
                guard let controller else {
                    return RelayAppsHostLayout(size: size, safeInsets: .zero, top: 0.0, bottom: 0.0, topCornerRadius: 0.0, bottomCornerRadius: 0.0)
                }
                if let layout = controller.currentlyAppliedLayout {
                    let top = controller.navigationLayout(layout: layout).navigationFrame.maxY
                    return RelayAppsHostLayout(size: size, safeInsets: layout.safeInsets, top: top, bottom: layout.intrinsicInsets.bottom + layout.safeInsets.bottom, topCornerRadius: 0.0, bottomCornerRadius: 0.0)
                }
                let top = controller.navigationBar?.frame.maxY ?? controller.view.safeAreaInsets.top
                return RelayAppsHostLayout(size: size, safeInsets: controller.view.safeAreaInsets, top: top, bottom: controller.view.safeAreaInsets.bottom, topCornerRadius: 0.0, bottomCornerRadius: 0.0)
            }, uiHost: {
                return cardHost
            }, presentFullScreen: { [weak navigationController] appView in
                // ⤢ in the card: the same app view (no reload) on the root stack.
                navigationController?.pushViewController(RelayAppScreen(context: context, appView: appView), animated: false, completion: {})
            })
            if presented != nil {
                return
            }
        }
        navigationController?.pushViewController(RelayAppScreen(context: context, appId: appId, path: path))
    }

    /// Opens a widget's app at the widget's `open` path (a launcher peek), noting the widget as used.
    @MainActor
    public static func openWidget(context: AccountContext, appId: String, widget: String, over controller: ViewController?, sourceView: UIView?, navigationController: NavigationController?) {
        let manager = RelayAppsManager.manager(accountId: context.account.id)
        RelayAppsRecents.recents(for: manager).noteWidget(app: appId, widget: widget)
        let spec = manager.layout.widget(appId, widget)
        guard manager.hasPage(appId), spec?.opensApp != false else {
            return
        }
        self.open(context: context, appId: appId, path: spec?.open, icon: false, over: controller, sourceView: sourceView, navigationController: navigationController)
    }

    /// The widget's last picture (web or native renderer), at the size it has on the Apps tab (else its default).
    @MainActor
    public static func widgetPicture(manager: RelayAppsManager, appId: String, widget: String) -> UIImage? {
        var sizes: [RelayWidgetSize] = []
        for item in manager.layout.items {
            if case let .widget(app, id, size) = item, app == appId, id == widget {
                sizes.append(size)
            }
        }
        if let spec = manager.layout.widget(appId, widget) {
            sizes.append(spec.defaultSize)
            sizes.append(contentsOf: spec.sizes)
        }
        for size in sizes {
            let key = RelayWidgetHost.Key(app: appId, widget: widget, size: size)
            // Only a picture of the current head and data (an older one stays on a tile while its page reloads).
            if let image = manager.widgets.currentSnapshot(key) ?? manager.nativeWidgets.snapshot(key) {
                return image
            }
        }
        // A widget the Apps tab has not drawn (or not since a push): the Apps drawer's picture of it, the newest there is
        // (possibly a little stale).
        let pictures = RelayAppsDrawerPictures(manager: manager)
        for size in sizes {
            if let image = pictures.picture(RelayWidgetHost.Key(app: appId, widget: widget, size: size)).image {
                return image
            }
        }
        return nil
    }
}

/// What an app's card over a chat asks of Relay's navigation; the card keeps it while it is up.
@MainActor
private final class RelayAppsCardHost: RelayAppsUIHost {
    private let context: AccountContext
    private weak var controller: ViewController?
    private weak var navigationController: NavigationController?

    init(context: AccountContext, controller: ViewController, navigationController: NavigationController?) {
        self.context = context
        self.controller = controller
        self.navigationController = navigationController
    }

    func relayAppsAskBot(_ app: RelayAppSummary) {
        guard let navigationController = self.navigationController else { return }
        RelayAppsNavigation.openChat(context: self.context, app: app, navigationController: navigationController)
    }

    func relayAppsConfirm(title: String, message: String, action: String, perform: @escaping () -> Void) {
        guard let controller = self.controller else { return }
        RelayAppsNavigation.confirm(context: self.context, on: controller, title: title, message: message, action: action, perform: perform)
    }

    func relayAppsOpenLink(_ url: String, open: RelayLinkOpen?) {
        RelayLinkOpener.open(context: self.context, url: url, open: open, navigationController: self.navigationController)
    }
}
