import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import AccountContext
import PresentationDataUtils
import ContextUI
import RelayAppsCore

/// Relay's menus and sheets in Telegram's own components (the owner's standard, 2026-12-14: "the app must feel
/// perfectly like Telegram"): a long press on a Hub card, a Hub panel tile or an Apps tile lifts it out of the screen
/// into Telegram's context menu (ContextController: blur, spring, haptic, rows, pushed submenus with Back), the app
/// screen's "…" opens the same menu from the button, and the Hub's choices are Telegram's action sheet. RelayAppsCore
/// describes them as UIKit values (`RelayMenus`); this turns them into Telegram's items. Also sets the language of
/// Relay's own words (`RelayAppsStrings`) to Telegram's.
@MainActor
public enum RelayTelegramMenus {
    private final class ContextBox {
        weak var context: AccountContext?
    }

    private static let box = ContextBox()
    private static var languageDisposable: Disposable?

    /// Installs the presenters for `context`'s account (the latest account installed wins: one is on screen).
    public static func install(context: AccountContext) {
        self.box.context = context
        self.languageDisposable?.dispose()
        self.languageDisposable = (context.sharedContext.presentationData
        |> map { $0.strings.baseLanguageCode }
        |> distinctUntilChanged
        |> deliverOnMainQueue).startStrict(next: { code in
            RelayAppsStrings.language = RelayAppsStrings.language(code: code)
        })
        RelayMenus.present = { menu, source, dismissed in
            guard let context = RelayTelegramMenus.box.context else {
                return false
            }
            return RelayTelegramMenus.present(context: context, menu: menu, source: source, dismissed: dismissed)
        }
        RelayMenus.presentSheet = { title, actions, dismissed in
            guard let context = RelayTelegramMenus.box.context else {
                return false
            }
            return RelayTelegramMenus.presentSheet(context: context, title: title, actions: actions, dismissed: dismissed)
        }
    }

    #if DEBUG
    /// Debug remote: the menu up now and its rows' titles (as the menu shows them).
    public static weak var lastController: ContextController?
    public static var lastTitles: [String] = []
    #endif

    // MARK: The context menu

    private static func present(context: AccountContext, menu: UIMenu, source: RelayMenus.Source, dismissed: @escaping () -> Void) -> Bool {
        guard let view = source.view, let window = context.sharedContext.mainWindow, view.window != nil else {
            return false
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        #if DEBUG
        self.lastTitles = []
        #endif
        let items = self.items(menu, presentationData: presentationData, header: true)
        guard !items.isEmpty else {
            return false
        }
        var restore: (() -> Void)?
        var extractedHolder: ContextExtractedContentContainingView?
        let contentSource: ContextContentSource
        if source.extract, let superview = view.superview, let snapshot = view.snapshotView(afterScreenUpdates: true) {
            // Telegram lifts the item itself out of the screen (its chat rows, its tiles): a copy of the view goes
            // into a containing view where it stands, and the original hides until the copy is put back.
            // The untransformed frame (a grid tile scales while pressed; `frame` is undefined under a transform).
            let frame = CGRect(x: view.center.x - view.bounds.width / 2.0, y: view.center.y - view.bounds.height / 2.0, width: view.bounds.width, height: view.bounds.height)
            let holder = ContextExtractedContentContainingView(frame: frame)
            holder.contentView.frame = holder.bounds
            holder.contentRect = holder.bounds
            snapshot.frame = holder.contentView.bounds
            holder.contentView.layer.cornerRadius = source.cornerRadius
            holder.contentView.layer.cornerCurve = .continuous
            holder.contentView.clipsToBounds = source.cornerRadius > 0.0
            holder.contentView.addSubview(snapshot)
            holder.isUserInteractionEnabled = false
            superview.insertSubview(holder, aboveSubview: view)
            let wasHidden = view.isHidden
            view.isHidden = true
            restore = { [weak view, weak holder] in
                holder?.removeFromSuperview()
                view?.isHidden = wasHidden
            }
            extractedHolder = holder
            contentSource = .extracted(RelayExtractedContentSource(holder: holder))
        } else {
            contentSource = .reference(RelayReferenceContentSource(view: view))
        }
        let controller = makeContextController(context: context, presentationData: presentationData, source: contentSource, items: .single(ContextController.Items(content: .list(items))), recognizer: nil, gesture: nil)
        var finished = false
        let finish = {
            guard !finished else {
                return
            }
            finished = true
            restore?()
            dismissed()
        }
        if let holder = extractedHolder {
            // The copy is back in its slot when the controller calls this (Telegram's rows keep their slot empty until
            // then); `dismissed` comes as the animation starts, so it is only the fallback (`dismissNow`).
            holder.onDismiss = finish
            controller.dismissed = {
                // A dismissal without the put-back (`dismissNow`) still brings the original back.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: finish)
            }
        } else {
            controller.dismissed = finish
        }
        #if DEBUG
        self.lastController = controller
        #endif
        window.presentInGlobalOverlay(controller)
        self.raiseOverCoveringHost(controller)
        return true
    }

    /// The Hub panel and the Apps drawer are views on the root navigation's view, added after (so above) Display's
    /// global overlay container: a menu or a sheet presented there came up under them (QA 2026-12-14: a panel card's
    /// menu was covered by the panel). The overlay container goes above the covering host while one is up.
    private static func raiseOverCoveringHost(_ controller: ViewController) {
        let raise = {
            guard let host = RelayHubPanelHostController.covering?.view, let parent = host.superview else {
                return
            }
            var view: UIView? = controller.view
            while let current = view, let superview = current.superview {
                if superview === parent {
                    if let hostIndex = parent.subviews.firstIndex(of: host), let index = parent.subviews.firstIndex(of: current), index < hostIndex {
                        parent.bringSubviewToFront(current)
                    }
                    return
                }
                view = superview
            }
        }
        raise()
        DispatchQueue.main.async(execute: raise)
    }

    /// The menu's elements as Telegram's rows: its title as a small header, an inline submenu as a section after a
    /// separator, another submenu as a row that pushes its rows (with Back), an action as a row (destructive in red, a
    /// chosen one of a choice with Telegram's check).
    private static func items(_ menu: UIMenu, presentationData: PresentationData, header: Bool, pushed: Bool = false) -> [ContextMenuItem] {
        var items: [ContextMenuItem] = []
        if header, !menu.title.isEmpty {
            let noAction: ((ContextControllerProtocol?, @escaping (ContextMenuActionResult) -> Void) -> Void)? = nil
            items.append(.action(ContextMenuActionItem(text: menu.title, textLayout: .multiline, textFont: .small, icon: { _ in nil }, action: noAction)))
            items.append(.separator)
        }
        // A choice (Size, Tap Opens): one of its actions is on; its rows show the check, not their pictures.
        // Only a pushed submenu (Size, Tap Opens): a root menu with one switched-on row ("Automatic Purchases") keeps
        // its pictures.
        let isChoice = pushed && menu.children.contains { ($0 as? UIAction)?.state == .on } && menu.children.allSatisfy { $0 is UIAction }
        // An inline section stands between separators, as UIKit draws it: before it, and before what follows it.
        var separateNext = false
        for element in menu.children {
            if separateNext, let last = items.last, !self.isSeparator(last) {
                items.append(.separator)
            }
            separateNext = false
            if let submenu = element as? UIMenu {
                if submenu.options.contains(.displayInline) {
                    let section = self.items(submenu, presentationData: presentationData, header: false)
                    guard !section.isEmpty else {
                        continue
                    }
                    if let last = items.last, !self.isSeparator(last) {
                        items.append(.separator)
                    }
                    items.append(contentsOf: section)
                    separateNext = true
                    continue
                }
                let image = submenu.image
                let title = submenu.title
                #if DEBUG
                self.lastTitles.append(title)
                #endif
                let subtitle = RelayMenus.subtitle(of: submenu)
                items.append(.action(ContextMenuActionItem(text: title, textLayout: subtitle.map { .secondLineWithValue($0) } ?? .twoLinesMax, icon: { theme in
                    return self.tinted(image, color: theme.contextMenu.primaryColor)
                }, action: { c, _ in
                    var subItems: [ContextMenuItem] = [
                        .action(ContextMenuActionItem(text: presentationData.strings.Common_Back, icon: { theme in
                            return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Back"), color: theme.contextMenu.primaryColor)
                        }, iconPosition: .left, action: { c, _ in
                            c?.popItems()
                        })),
                        .separator
                    ]
                    subItems.append(contentsOf: self.items(UIMenu(title: "", children: submenu.children), presentationData: presentationData, header: false, pushed: true))
                    c?.pushItems(items: .single(ContextController.Items(content: .list(subItems))))
                })))
            } else if let action = element as? UIAction {
                let destructive = action.attributes.contains(.destructive)
                let checked = action.state == .on
                let image = action.image
                #if DEBUG
                self.lastTitles.append(action.title)
                #endif
                let textLayout: ContextMenuActionItemTextLayout
                if #available(iOS 16.0, *), let subtitle = action.subtitle, !subtitle.isEmpty {
                    textLayout = .secondLineWithValue(subtitle)
                } else {
                    textLayout = .twoLinesMax
                }
                items.append(.action(ContextMenuActionItem(text: action.title, textColor: destructive ? .destructive : .primary, textLayout: textLayout, icon: { theme in
                    if checked {
                        return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Check"), color: theme.contextMenu.primaryColor)
                    }
                    if isChoice {
                        // A clear check-sized picture: the choice's titles stay aligned with the chosen one's.
                        let size = UIImage(bundleImageName: "Chat/Context Menu/Check")?.size ?? CGSize(width: 24.0, height: 24.0)
                        return generateImage(size, rotatedContext: { size, context in
                            context.clear(CGRect(origin: .zero, size: size))
                        })
                    }
                    return self.tinted(image, color: destructive ? theme.contextMenu.destructiveColor : theme.contextMenu.primaryColor)
                }, action: { c, _ in
                    // The row's work after the menu has gone: it may present a confirmation, a card or a sheet.
                    c?.dismiss(completion: {
                        RelayMenus.perform(action)
                    })
                })))
            }
        }
        return items
    }

    private static func isSeparator(_ item: ContextMenuItem) -> Bool {
        if case .separator = item {
            return true
        }
        return false
    }

    /// An SF Symbol at Telegram's context menu icon size, in the row's colour.
    private static func tinted(_ image: UIImage?, color: UIColor) -> UIImage? {
        guard let image else {
            return nil
        }
        if image.renderingMode == .alwaysOriginal {
            // A picture in its own colours (a Hub card's visual): as it is.
            return image
        }
        let configured = image.withConfiguration(UIImage.SymbolConfiguration(pointSize: 17.0, weight: .regular))
        return generateTintedImage(image: configured, color: color)
    }

    // MARK: The action sheet

    private static func presentSheet(context: AccountContext, title: String?, actions: [RelayMenus.SheetAction], dismissed: @escaping () -> Void) -> Bool {
        guard let window = context.sharedContext.mainWindow else {
            return false
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let sheet = ActionSheetController(presentationData: presentationData)
        var rows: [ActionSheetItem] = []
        if let title, !title.isEmpty {
            rows.append(ActionSheetTextItem(title: title))
        }
        for action in actions {
            rows.append(ActionSheetButtonItem(title: action.title, color: action.destructive ? .destructive : .accent, action: { [weak sheet] in
                sheet?.dismissAnimated()
                action.handler()
            }))
        }
        sheet.setItemGroups([
            ActionSheetItemGroup(items: rows),
            ActionSheetItemGroup(items: [
                ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, color: .accent, font: .bold, action: { [weak sheet] in
                    sheet?.dismissAnimated()
                })
            ])
        ])
        sheet.dismissed = { _ in
            dismissed()
        }
        window.presentInGlobalOverlay(sheet)
        self.raiseOverCoveringHost(sheet)
        return true
    }
}

private final class RelayExtractedContentSource: ContextExtractedContentSource {
    let keepInPlace: Bool = false
    let ignoreContentTouches: Bool = true
    let blurBackground: Bool = true
    private weak var holder: ContextExtractedContentContainingView?

    init(holder: ContextExtractedContentContainingView) {
        self.holder = holder
    }

    func takeView() -> ContextControllerTakeViewInfo? {
        guard let holder = self.holder else {
            return nil
        }
        return ContextControllerTakeViewInfo(containingItem: .view(holder), contentAreaInScreenSpace: mainWindowScreenBounds)
    }

    func putBack() -> ContextControllerPutBackViewInfo? {
        return ContextControllerPutBackViewInfo(contentAreaInScreenSpace: mainWindowScreenBounds)
    }
}

private final class RelayReferenceContentSource: ContextReferenceContentSource {
    let keepInPlace: Bool = false
    private weak var view: UIView?

    init(view: UIView) {
        self.view = view
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        guard let view = self.view else {
            return nil
        }
        return ContextControllerReferenceViewInfo(referenceView: view, contentAreaInScreenSpace: mainWindowScreenBounds)
    }
}
