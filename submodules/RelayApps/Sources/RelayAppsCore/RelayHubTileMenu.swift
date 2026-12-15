import Foundation
import UIKit

/// A Hub tile's long-press menu (docs/relay-nav-activity-hub.md §5.3), shared by the chat list's inline Hub and the
/// panel: relevance choices, Move to Top, Size, Open Chat, Smart Hub (the switch moved here from a row of the Hub,
/// the owner's TestFlight 32304 feedback), Mute <bot>, Remove.
@MainActor
public enum RelayHubTileMenu {
    /// One item of the inline Hub's card menu: the menu shows it, VoiceOver offers it as a custom action.
    public struct Item {
        public var title: String
        public var image: String
        public var destructive: Bool
        public var checked: Bool?
        public var handler: () -> Void
        /// A submenu's items (Hide for Now ▸ 1 Hour / Until Tomorrow / A Week); the handler is then unused.
        public var children: [Item] = []

        /// Leaf items, a submenu's as "Hide for Now: 1 Hour" (VoiceOver's custom actions).
        public static func flatten(_ items: [Item]) -> [Item] {
            return items.flatMap { item -> [Item] in
                guard !item.children.isEmpty else {
                    return [item]
                }
                return item.children.map { child in
                    var child = child
                    child.title = "\(item.title): \(child.title)"
                    return child
                }
            }
        }
    }

    /// The compact cards' menu, the band's and the panel's (the same on Android): Smart Hub on: Always Show, Open
    /// Chat, Hide for Now ▸, Show Less Like This, Mute <bot>, Smart Hub ✓, Remove; off: Move to Top, Open Chat,
    /// Mute <bot>, Smart Hub, Remove. No Size (every card is one size).
    public static func compactItems(tile: RelayHubTile, store: RelayHubStore, recompose: @escaping () -> Void, openChat: @escaping (RelayHubWidget) -> Void, setSmart: @escaping (Bool) -> Void) -> [Item] {
        let S = RelayAppsStrings.current
        let widget = tile.widget
        var items: [Item] = []
        if store.hasRelevance, store.smartHub {
            let pinned = store.isPinned(widget.id)
            items.append(Item(title: pinned ? S.stopAlwaysShowing : S.alwaysShow, image: pinned ? "pin.slash" : "pin", destructive: false, checked: nil) {
                store.setAlwaysShow(widget.id, !pinned)
                recompose()
            })
        } else {
            items.append(Item(title: S.moveToTop, image: "arrow.up.to.line", destructive: false, checked: nil) {
                store.moveToTop(widget.id)
                recompose()
            })
        }
        items.append(Item(title: S.openChat(with: widget.botName), image: "bubble.left", destructive: false, checked: nil) {
            openChat(widget)
        })
        if store.hasRelevance, store.smartHub {
            let options: [(String, RelevancePerson.SnoozeOption)] = [(S.oneHour, .hour), (S.untilTomorrow, .tomorrow), (S.aWeek, .week)]
            items.append(Item(title: S.hideForNow, image: "moon.zzz", destructive: false, checked: nil, handler: {}, children: options.map { title, option in
                Item(title: title, image: "moon.zzz", destructive: false, checked: nil) {
                    store.hideForNow(widget.id, option)
                    recompose()
                }
            }))
            items.append(Item(title: S.showLess, image: "hand.thumbsdown", destructive: false, checked: nil) {
                store.showLess(widget.id)
                recompose()
            })
        }
        items.append(Item(title: S.mute(widget.botName), image: "speaker.slash", destructive: false, checked: nil) {
            Task { @MainActor in
                await store.setMuted(bot: widget.bot, muted: true)
            }
        })
        if store.hasRelevance {
            let on = store.smartHub
            items.append(Item(title: S.smartHub, image: "sparkles", destructive: false, checked: on) {
                setSmart(!on)
            })
        }
        items.append(Item(title: S.remove, image: "trash", destructive: true, checked: nil) {
            Task { @MainActor in
                await store.remove(widget.id)
            }
        })
        return items
    }

    /// The items as a menu (Remove in a section of its own, last).
    public static func menu(tile: RelayHubTile, items: [Item]) -> UIMenu {
        let S = RelayAppsStrings.current
        let actions: [UIMenuElement] = items.map { item -> UIMenuElement in
            if !item.children.isEmpty {
                return UIMenu(title: item.title, image: UIImage(systemName: item.image), children: item.children.map { child in
                    RelayMenus.action(title: child.title) {
                        child.handler()
                    }
                })
            }
            return RelayMenus.action(title: item.title, image: UIImage(systemName: item.image), attributes: item.destructive ? .destructive : [], state: item.checked == true ? .on : .off) {
                item.handler()
            }
        }
        let main = actions.enumerated().filter { !items[$0.offset].destructive }.map(\.element) as [UIMenuElement]
        let destructive = actions.enumerated().filter { items[$0.offset].destructive }.map(\.element) as [UIMenuElement]
        let widget = tile.widget
        // The card draws no avatar (option B, 2026-12-07): the header says whose it is.
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title)\n\(S.from(widget.botName))"
        let title = tile.reason.map { "\(name)\n\(S.shown($0))" } ?? name
        return UIMenu(title: title, children: main + (destructive.isEmpty ? [] : [UIMenu(title: "", options: .displayInline, children: destructive)]))
    }

    public static func make(tile: RelayHubTile, store: RelayHubStore, recompose: @escaping () -> Void, openChat: @escaping (RelayHubWidget) -> Void, setSmart: @escaping (Bool) -> Void) -> UIMenu {
        let S = RelayAppsStrings.current
        let widget = tile.widget
        var children: [UIMenuElement] = []
        if store.hasRelevance {
            // Relevance (design §5.2), above Size: the person's choices about this widget.
            let pinned = store.isPinned(widget.id)
            children.append(RelayMenus.action(title: pinned ? S.stopAlwaysShowing : S.alwaysShow, image: UIImage(systemName: pinned ? "pin.slash" : "pin")) {
                store.setAlwaysShow(widget.id, !pinned)
                recompose()
            })
            let options: [(String, RelevancePerson.SnoozeOption)] = [(S.oneHour, .hour), (S.untilTomorrow, .tomorrow), (S.aWeek, .week)]
            children.append(UIMenu(title: S.hideForNow, image: UIImage(systemName: "moon.zzz"), children: options.map { title, option in
                RelayMenus.action(title: title) {
                    store.hideForNow(widget.id, option)
                    recompose()
                }
            }))
            children.append(RelayMenus.action(title: S.showLess, image: UIImage(systemName: "hand.thumbsdown")) {
                store.showLess(widget.id)
                recompose()
            })
        }
        children.append(RelayMenus.action(title: S.moveToTop, image: UIImage(systemName: "arrow.up.to.line")) {
            store.moveToTop(widget.id)
            recompose()
        })
        if widget.canResize {
            let options = RelayHubSize.allCases.filter { widget.sizes.contains($0) }
            children.append(UIMenu(title: S.size, image: UIImage(systemName: "square.resize"), children: options.map { size in
                RelayMenus.action(title: size.title, state: tile.size == size ? .on : .off) {
                    store.setSize(size, for: widget.id)
                    recompose()
                }
            }))
        }
        children.append(RelayMenus.action(title: S.openChat(with: widget.botName), image: UIImage(systemName: "bubble.left")) {
            openChat(widget)
        })
        if store.hasRelevance {
            let on = store.smartHub
            children.append(RelayMenus.action(title: S.smartHub, image: UIImage(systemName: "sparkles"), state: on ? .on : .off) {
                setSmart(!on)
            })
        }
        // One order on both platforms (X5): ... Open Chat, Mute <bot>, Remove; destructive last, only Remove red.
        children.append(UIMenu(title: "", options: .displayInline, children: [
            RelayMenus.action(title: S.mute(widget.botName), image: UIImage(systemName: "speaker.slash")) {
                Task { @MainActor in
                    await store.setMuted(bot: widget.bot, muted: true)
                }
            },
            RelayMenus.action(title: S.remove, image: UIImage(systemName: "trash"), attributes: .destructive) {
                Task { @MainActor in
                    await store.remove(widget.id)
                }
            },
        ]))
        // The title line: the verdict's reason when a rule placed the tile ("Shown: beans run out in about 3 days").
        // The card draws no avatar (option B, 2026-12-07): the header says whose it is.
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title)\n\(S.from(widget.botName))"
        let title = tile.reason.map { "\(name)\n\(S.shown($0))" } ?? name
        return UIMenu(title: title, children: children)
    }
}
