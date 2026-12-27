import Foundation
import UIKit

/// The long-press menus of the Apps tab's tiles and the Hub's cards, and the Hub's footer sheet, described once as UIKit
/// values (`UIMenu`, `UIAction`) and shown the Telegram way in Relay.
///
/// The owner's standard (2026-12-14, "the app must feel perfectly like Telegram"): a long press anywhere in Relay lifts
/// the item and opens Telegram's context menu (ContextController: its blur, its spring, its haptic, its rows and
/// submenus), and choices come up as Telegram's action sheet. RelayAppsCore cannot import Telegram, so Relay's adapter
/// sets `present` and `presentSheet`; the Relay Lab, which has no Telegram, keeps UIKit's context menu and alert sheet.
///
/// A `UIAction`'s handler cannot be called from outside UIKit, so the menus build their actions with `action(…)`, which
/// keeps each handler by the action's identifier for `perform(_:)`.
@MainActor
public enum RelayMenus {
    /// What a menu comes out of.
    public struct Source {
        /// The view lifted out of the screen while the menu is up (Telegram's extracted preview): an icon, a tile, a card.
        public weak var view: UIView?
        public var cornerRadius: CGFloat
        /// Lift the view out (a tile, a card); false: the menu only points at it (a button, as Telegram's "more").
        public var extract: Bool

        public init(view: UIView, cornerRadius: CGFloat, extract: Bool = true) {
            self.view = view
            self.cornerRadius = cornerRadius
            self.extract = extract
        }
    }

    /// One choice of a sheet.
    public struct SheetAction {
        public var title: String
        public var destructive: Bool
        public var handler: () -> Void

        public init(title: String, destructive: Bool = false, handler: @escaping () -> Void) {
            self.title = title
            self.destructive = destructive
            self.handler = handler
        }
    }

    /// Relay: shows `menu` (its title as the header, inline submenus as sections, other submenus pushed) out of
    /// `source` with Telegram's context menu, and calls `dismissed` when it is gone. False: it could not (UIKit's then).
    public static var present: ((UIMenu, Source, @escaping () -> Void) -> Bool)?
    /// Relay: Telegram's action sheet (a title, these actions and a Cancel); `dismissed` runs when it is gone, after an
    /// action's handler. False: it could not.
    public static var presentSheet: ((String?, [SheetAction], @escaping () -> Void) -> Bool)?

    private static var handlers: [UIAction.Identifier: () -> Void] = [:]
    private static var subtitles: [UIMenu.Identifier: String] = [:]

    /// A submenu row with a second line (Telegram's two-line row; UIKit's `UIMenu.subtitle` setter is iOS 16+).
    public static func submenu(title: String, subtitle: String?, image: UIImage?, children: [UIMenuElement]) -> UIMenu {
        let identifier = UIMenu.Identifier("relay.submenu.\(UUID().uuidString)")
        if let subtitle, !subtitle.isEmpty {
            self.subtitles[identifier] = subtitle
        }
        return UIMenu(title: title, image: image, identifier: identifier, children: children)
    }

    /// A submenu's second line (`submenu(…)`), nil for none.
    public static func subtitle(of menu: UIMenu) -> String? {
        return self.subtitles[menu.identifier]
    }

    /// A menu action whose handler `perform(_:)` can call (UIKit's menu calls it as usual).
    public static func action(title: String, subtitle: String? = nil, image: UIImage? = nil, attributes: UIMenuElement.Attributes = [], state: UIMenuElement.State = .off, handler: @escaping () -> Void) -> UIAction {
        let identifier = UIAction.Identifier("relay.menu.\(UUID().uuidString)")
        self.handlers[identifier] = handler
        let action: UIAction
        if let subtitle, #available(macCatalyst 16.0, *) {
            action = UIAction(title: title, subtitle: subtitle, image: image, identifier: identifier, attributes: attributes, state: state) { _ in
                handler()
            }
        } else {
            action = UIAction(title: title, image: image, identifier: identifier, attributes: attributes, state: state) { _ in
                handler()
            }
        }
        return action
    }

    /// Runs the action's handler; false for an action not made by `action(…)`.
    @discardableResult
    public static func perform(_ action: UIAction) -> Bool {
        guard let handler = self.handlers[action.identifier] else {
            return false
        }
        handler()
        return true
    }

    /// Shows the menu `make` builds pointing at `button` (Telegram's "more" button), when Relay presents menus. False:
    /// not presented (the button's own UIKit menu is the fallback).
    @discardableResult
    public static func showFromButton(_ button: UIView, make: () -> UIMenu?) -> Bool {
        guard let present = self.present else {
            return false
        }
        self.beginMenu()
        guard let menu = make() else {
            return false
        }
        return present(menu, Source(view: button, cornerRadius: 0.0, extract: false), {})
    }

    /// A UIKit view controller is presented over the window's root (the Hidden for Now sheet): Telegram's menus and
    /// sheets go to Display's overlay, which is under it, so UIKit's are used there (QA 2026-12-14: the Hidden for Now
    /// row's actions came up behind its sheet).
    public static func uikitModalUp(over view: UIView?) -> Bool {
        guard let root = view?.window?.rootViewController, let presented = root.presentedViewController else {
            return false
        }
        return !presented.isBeingDismissed
    }

    /// Forgets the handlers of menus no longer shown (called as a new menu is built).
    static func beginMenu() {
        self.handlers.removeAll()
        self.subtitles.removeAll()
    }

    /// Shows `actions` as a sheet: Telegram's in Relay, else a UIKit action sheet from `presenter` (anchored on `anchor`
    /// on an iPad).
    public static func showSheet(title: String?, actions: [SheetAction], presenter: UIViewController?, anchor: UIView?, dismissed: @escaping () -> Void = {}) {
        if !self.uikitModalUp(over: anchor ?? presenter?.view), presenter?.presentingViewController == nil, let presentSheet = self.presentSheet, presentSheet(title, actions, dismissed) {
            return
        }
        guard let presenter else {
            dismissed()
            return
        }
        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for action in actions {
            sheet.addAction(UIAlertAction(title: action.title, style: action.destructive ? .destructive : .default) { _ in
                action.handler()
                dismissed()
            })
        }
        sheet.addAction(UIAlertAction(title: RelayAppsStrings.current.cancel, style: .cancel) { _ in
            dismissed()
        })
        if let popover = sheet.popoverPresentationController, let anchor {
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        }
        presenter.present(sheet, animated: true)
    }
}

/// WebKit begins its own touch recognizers before a menu hold. Keep the
/// tile's hold eligible, but still let a scroll or sheet drag cancel it.
private final class RelayWidgetHold: UILongPressGestureRecognizer {
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
        if let container = self.view, let child = other.view, child !== container,
           child.isDescendant(of: container), !(other is UIPanGestureRecognizer) {
            return false
        }
        return super.canBePrevented(by: other)
    }
}

/// A view's long press for its menu: Telegram's context menu while Relay presents menus (`RelayMenus.present`), else
/// UIKit's context menu interaction (the Relay Lab). Keep one per view.
@MainActor
public final class RelayMenuTrigger: NSObject, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private weak var view: UIView?
    /// The menu, or nil for none now.
    private let menu: () -> UIMenu?
    /// What lifts out (Telegram) / is previewed (UIKit), and its corner radius; nil: the view itself.
    private let preview: () -> (UIView, CGFloat)?
    /// The menu came up (true) and went (false).
    private let shown: (Bool) -> Void
    private let longPress: UILongPressGestureRecognizer
    private var isShowing = false

    public init(view: UIView, interactiveWidget: Bool = false, preview: @escaping () -> (UIView, CGFloat)? = { nil }, menu: @escaping () -> UIMenu?, shown: @escaping (Bool) -> Void = { _ in }) {
        self.view = view
        self.menu = menu
        self.preview = preview
        self.shown = shown
        self.longPress = interactiveWidget ? RelayWidgetHold() : UILongPressGestureRecognizer()
        super.init()
        // About Telegram's own long-press delay on a list row.
        self.longPress.minimumPressDuration = 0.4
        self.longPress.addTarget(self, action: #selector(self.pressed(_:)))
        self.longPress.delegate = self
        view.addGestureRecognizer(self.longPress)
        view.addInteraction(UIContextMenuInteraction(delegate: self))
        // VoiceOver: the menu as a custom action (a view with its own actions, the Hub card's, replaces it).
        if view.accessibilityCustomActions == nil {
            view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: RelayAppsStrings.current.actions) { [weak self] _ in
                return self?.open() ?? false
            }]
        }
    }

    /// Opens the menu as the long press would (debug, VoiceOver's magic tap). False: no menu now.
    @discardableResult
    public func open() -> Bool {
        guard self.usesTelegram, !self.isShowing, let view = self.view, view.window != nil else {
            return false
        }
        RelayMenus.beginMenu()
        guard let menu = self.menu(), let present = RelayMenus.present else {
            return false
        }
        let (source, radius) = self.preview() ?? (view, view.layer.cornerRadius)
        self.isShowing = true
        self.shown(true)
        let presented = present(menu, RelayMenus.Source(view: source, cornerRadius: radius)) { [weak self] in
            guard let self, self.isShowing else {
                return
            }
            self.isShowing = false
            self.shown(false)
        }
        if !presented {
            self.isShowing = false
            self.shown(false)
        }
        return presented
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else {
            return
        }
        self.open()
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        return self.usesTelegram && !self.isShowing
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer is RelayWidgetHold, let view = self.view,
              let child = other.view, child !== view, child.isDescendant(of: view) else { return false }
        return !(other is UIPanGestureRecognizer)
    }

    /// Telegram's menu while Relay presents menus and no UIKit modal is up (there UIKit's menu, which shows above it).
    private var usesTelegram: Bool {
        return RelayMenus.present != nil && !RelayMenus.uikitModalUp(over: self.view)
    }

    /// Not with the list's or the card's pans: a drag before the press fails the long press (UIKit's slop), and once
    /// the menu is up nothing scrolls under it.

    // MARK: UIContextMenuInteractionDelegate (the Relay Lab)

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !self.usesTelegram else {
            return nil
        }
        RelayMenus.beginMenu()
        guard let menu = self.menu() else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        self.shown(true)
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        if let animator {
            animator.addCompletion { [weak self] in
                self?.shown(false)
            }
        } else {
            self.shown(false)
        }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let (view, radius) = self.preview(), view.window != nil else {
            return nil
        }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: radius)
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: view, parameters: parameters)
    }
}
