import Foundation
import UIKit

/// One menu for the same widget in the Apps grid and in the pull-up drawer.
/// The two surfaces differ in how they open a card and refresh their layout.
@MainActor
protocol RelayWidgetMenuSource: AnyObject {
    var manager: RelayAppsManager { get }
    var relevance: RelayAppsRelevance { get }
    var widgetMenuHost: RelayAppsUIHost? { get }
    func applyRelevanceNow()
    func relevanceTitle(_ target: RelevanceTarget) -> String?
    func opens(_ item: RelayAppsGridItem) -> Bool
    func openApp(_ app: String, from item: RelayAppsGridItem)
    func openWidget(app: String, widget: String, path: String)
    func widgetMenuChanged()
}

extension RelayWidgetMenuSource {
    func appMenuChildren(_ app: RelayAppSummary) -> [UIMenuElement] {
        return relayBackgroundTabsMenu(self.manager.native.backgroundTabs, appId: app.id) + relayAppTaskMenu(agent: self.manager.agent, appId: app.id) + [
            RelayMenus.action(title: RelayAppsStrings.current.ask(app.botName), image: UIImage(systemName: "bubble.left")) { [weak self] in
                self?.widgetMenuHost?.relayAppsAskBot(app)
            },
            RelayMenus.action(title: RelayAppsStrings.current.resetData, image: UIImage(systemName: "eraser")) { [weak self] in
                guard let self else { return }
                self.widgetMenuHost?.relayAppsConfirm(title: RelayAppsStrings.current.resetTitle(app.name), message: RelayAppsStrings.current.resetMessage, action: RelayAppsStrings.current.resetData) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.manager.resetStorage(app.id)
                        self.manager.widgets.appClosed(app.id)
                    }
                }
            },
            RelayMenus.action(title: RelayAppsStrings.current.delete, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] in
                guard let self else { return }
                self.widgetMenuHost?.relayAppsConfirm(title: RelayAppsStrings.current.deleteTitle(app.name), message: RelayAppsStrings.current.deleteMessage, action: RelayAppsStrings.current.delete) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        _ = await self.manager.delete(app.id)
                        self.widgetMenuChanged()
                    }
                }
            }
        ]
    }

    /// The tile menu's relevance items (design §5.2): Always Show, Hide for Now ▸, Show Less Like This.
    func relevanceMenu(_ target: RelevanceTarget, widget: Bool) -> UIMenu {
        var children: [UIMenuElement] = []
        if self.relevance.isPinned(target) {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.stopAlwaysShowing, image: UIImage(systemName: "pin.slash")) { [weak self] in
                self?.relevance.unpin(target)
                self?.applyRelevanceNow()
            })
        } else {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.alwaysShow, image: UIImage(systemName: "pin")) { [weak self] in
                self?.relevance.pin(target)
                self?.applyRelevanceNow()
            })
        }
        let options: [(String, RelevancePerson.SnoozeOption)] = [(RelayAppsStrings.current.oneHour, .hour), (RelayAppsStrings.current.untilTomorrow, .tomorrow), (RelayAppsStrings.current.aWeek, .week)]
        children.append(UIMenu(title: RelayAppsStrings.current.hideForNow, image: UIImage(systemName: "clock.arrow.circlepath"), children: options.map { title, option in
            RelayMenus.action(title: title) { [weak self] in
                self?.relevance.snooze(target, option)
                self?.applyRelevanceNow()
            }
        }))
        if widget {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.showLess, image: UIImage(systemName: "hand.thumbsdown")) { [weak self] in
                self?.relevance.showLess(target)
                self?.applyRelevanceNow()
            })
        }
        return UIMenu(title: "", options: .displayInline, children: children)
    }

    /// Tap Opens ▸ Card / Full Screen: the person's choice for the app's tiles on this device (docs/relay-apps-layout.md).
    func tapOpensMenu(_ app: String, icon: Bool) -> UIMenu {
        let mode = self.manager.openMode(app, icon: icon)
        return UIMenu(title: RelayAppsStrings.current.tapOpens, image: UIImage(systemName: "rectangle.expand.vertical"), children: [
            RelayMenus.action(title: RelayAppsStrings.current.card, image: UIImage(systemName: "rectangle.inset.filled"), state: mode == .expand ? .on : .off) { [weak self] in
                self?.manager.setOpenMode(app: app, mode: .expand)
            },
            RelayMenus.action(title: RelayAppsStrings.current.fullScreen, image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"), state: mode == .fullscreen ? .on : .off) { [weak self] in
                self?.manager.setOpenMode(app: app, mode: .fullscreen)
            }
        ])
    }

    /// Move to Top: the person's way to reorder (a bot's layout arranges the rest).
    func moveMenu(_ item: RelayAppsGridItem) -> [UIMenuElement] {
        func position(_ items: [RelayAppsGridItem]) -> (index: Int, top: Int)? {
            let top = items.first == .browser ? 1 : 0
            guard let index = items.firstIndex(where: { $0 == item || ($0.widgetKey != nil && $0.widgetKey == item.widgetKey) }), index > top else {
                return nil
            }
            return (index, top)
        }
        guard position(self.manager.layout.items) != nil else {
            return []
        }
        return [RelayMenus.action(title: RelayAppsStrings.current.moveToTop, image: UIImage(systemName: "arrow.up.to.line")) { [weak self] in
            // Where the tile is now (a pull may have moved things while the menu was up).
            guard let self, let at = position(self.manager.layout.items) else { return }
            self.manager.moveTile(from: at.index, to: at.top)
            self.widgetMenuChanged()
        }]
    }

    func widgetMenu(app: RelayAppSummary, spec: RelayWidgetSpec, size: RelayWidgetSize) -> UIMenu {
        var children: [UIMenuElement] = [self.relevanceMenu(.widget(app: app.id, widget: spec.id), widget: true)]
        if spec.sizes.count > 1 {
            children.append(UIMenu(title: RelayAppsStrings.current.size, image: UIImage(systemName: "square.resize"), children: spec.sizes.map { option in
                RelayMenus.action(title: option.title, state: option == size ? .on : .off) { [weak self] in
                    self?.manager.setWidgetSize(app: app.id, widget: spec.id, size: option)
                    self?.widgetMenuChanged()
                }
            }))
        }
        let native = self.manager.usesNativeWidget(app: app.id, spec: spec)
        let iconHidden = self.manager.hasPage(app.id) && self.manager.iconHidden(app.id)
        if native, spec.interactive, self.opens(.widget(app: app.id, widget: spec.id, size: size)) {
            // An interactive native widget takes its taps: the app opens from here (and from its name below).
            children.append(RelayMenus.action(title: RelayAppsStrings.current.openApp(app.name), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                self?.openWidget(app: app.id, widget: spec.id, path: spec.open)
            })
        } else if iconHidden {
            // No icon on the tab: the app opens from here too (at its start, as the icon would).
            children.append(RelayMenus.action(title: RelayAppsStrings.current.openApp(app.name), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                self?.openApp(app.id, from: .widget(app: app.id, widget: spec.id, size: size))
            })
        }
        if iconHidden {
            children.append(RelayMenus.action(title: RelayAppsStrings.current.showIcon, image: UIImage(systemName: "app.badge")) { [weak self] in
                self?.manager.setIconChoice(app: app.id, shown: true)
                self?.widgetMenuChanged()
            })
        }
        if RelayNativeWidgets.canSwitch(spec) {
            // The renderer switch (docs/relay-telegram-widgets.md §4.2): only widgets with both entries.
            let target = native ? "web" : "telegram"
            children.append(RelayMenus.action(title: native ? RelayAppsStrings.current.renderWithWeb : RelayAppsStrings.current.renderWithTelegram, image: UIImage(systemName: native ? "globe" : "paperplane")) { [weak self] in
                self?.manager.setWidgetRenderer(app: app.id, widget: spec.id, renderer: target)
                self?.widgetMenuChanged()
            })
        }
        if self.opens(.widget(app: app.id, widget: spec.id, size: size)) {
            children.append(self.tapOpensMenu(app.id, icon: false))
        }
        children.append(contentsOf: self.moveMenu(.widget(app: app.id, widget: spec.id, size: size)))
        children.append(RelayMenus.action(title: RelayAppsStrings.current.removeWidget, image: UIImage(systemName: "minus.circle")) { [weak self] in
            self?.manager.removeWidget(app: app.id, widget: spec.id)
            self?.widgetMenuChanged()
        })
        children.append(UIMenu(title: "", options: .displayInline, children: self.appMenuChildren(app)))
        var title = "\(spec.name) · \(app.name) · \(RelayAppsStrings.current.by(app.botName))"
        if let reason = self.relevanceTitle(.widget(app: app.id, widget: spec.id)) {
            title += "\n\(reason)"
        }
        return UIMenu(title: title, children: children)
    }
}
