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
        let widget = tile.widget
        var items: [Item] = []
        if store.hasRelevance, store.smartHub {
            let pinned = store.isPinned(widget.id)
            items.append(Item(title: pinned ? "Stop Always Showing" : "Always Show", image: pinned ? "pin.slash" : "pin", destructive: false, checked: nil) {
                store.setAlwaysShow(widget.id, !pinned)
                recompose()
            })
        } else {
            items.append(Item(title: "Move to Top", image: "arrow.up.to.line", destructive: false, checked: nil) {
                store.moveToTop(widget.id)
                recompose()
            })
        }
        items.append(Item(title: "Open Chat with \(widget.botName)", image: "bubble.left", destructive: false, checked: nil) {
            openChat(widget)
        })
        if store.hasRelevance, store.smartHub {
            let options: [(String, RelevancePerson.SnoozeOption)] = [("1 Hour", .hour), ("Until Tomorrow", .tomorrow), ("A Week", .week)]
            items.append(Item(title: "Hide for Now", image: "moon.zzz", destructive: false, checked: nil, handler: {}, children: options.map { title, option in
                Item(title: title, image: "moon.zzz", destructive: false, checked: nil) {
                    store.hideForNow(widget.id, option)
                    recompose()
                }
            }))
            items.append(Item(title: "Show Less Like This", image: "hand.thumbsdown", destructive: false, checked: nil) {
                store.showLess(widget.id)
                recompose()
            })
        }
        items.append(Item(title: "Mute \(widget.botName)", image: "speaker.slash", destructive: false, checked: nil) {
            Task { @MainActor in
                await store.setMuted(bot: widget.bot, muted: true)
            }
        })
        if store.hasRelevance {
            let on = store.smartHub
            items.append(Item(title: "Smart Hub", image: "sparkles", destructive: false, checked: on) {
                setSmart(!on)
            })
        }
        items.append(Item(title: "Remove", image: "trash", destructive: true, checked: nil) {
            Task { @MainActor in
                await store.remove(widget.id)
            }
        })
        return items
    }

    /// The items as a menu (Remove in a section of its own, last).
    public static func menu(tile: RelayHubTile, items: [Item]) -> UIMenu {
        let actions: [UIMenuElement] = items.map { item -> UIMenuElement in
            if !item.children.isEmpty {
                return UIMenu(title: item.title, image: UIImage(systemName: item.image), children: item.children.map { child in
                    UIAction(title: child.title) { _ in
                        child.handler()
                    }
                })
            }
            return UIAction(title: item.title, image: UIImage(systemName: item.image), attributes: item.destructive ? .destructive : [], state: item.checked == true ? .on : .off) { _ in
                item.handler()
            }
        }
        let main = actions.enumerated().filter { !items[$0.offset].destructive }.map(\.element) as [UIMenuElement]
        let destructive = actions.enumerated().filter { items[$0.offset].destructive }.map(\.element) as [UIMenuElement]
        let widget = tile.widget
        // The card draws no avatar (option B, 2026-12-07): the header says whose it is.
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title)\nfrom \(widget.botName)"
        let title = tile.reason.map { "\(name)\nShown: \($0)" } ?? name
        return UIMenu(title: title, children: main + (destructive.isEmpty ? [] : [UIMenu(title: "", options: .displayInline, children: destructive)]))
    }

    public static func make(tile: RelayHubTile, store: RelayHubStore, recompose: @escaping () -> Void, openChat: @escaping (RelayHubWidget) -> Void, setSmart: @escaping (Bool) -> Void) -> UIMenu {
        let widget = tile.widget
        var children: [UIMenuElement] = []
        if store.hasRelevance {
            // Relevance (design §5.2), above Size: the person's choices about this widget.
            let pinned = store.isPinned(widget.id)
            children.append(UIAction(title: pinned ? "Stop Always Showing" : "Always Show", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { _ in
                store.setAlwaysShow(widget.id, !pinned)
                recompose()
            })
            let options: [(String, RelevancePerson.SnoozeOption)] = [("1 Hour", .hour), ("Until Tomorrow", .tomorrow), ("A Week", .week)]
            children.append(UIMenu(title: "Hide for Now", image: UIImage(systemName: "moon.zzz"), children: options.map { title, option in
                UIAction(title: title) { _ in
                    store.hideForNow(widget.id, option)
                    recompose()
                }
            }))
            children.append(UIAction(title: "Show Less Like This", image: UIImage(systemName: "hand.thumbsdown")) { _ in
                store.showLess(widget.id)
                recompose()
            })
        }
        children.append(UIAction(title: "Move to Top", image: UIImage(systemName: "arrow.up.to.line")) { _ in
            store.moveToTop(widget.id)
            recompose()
        })
        if widget.canResize {
            let options = RelayHubSize.allCases.filter { widget.sizes.contains($0) }
            children.append(UIMenu(title: "Size", image: UIImage(systemName: "square.resize"), children: options.map { size in
                UIAction(title: size.title, state: tile.size == size ? .on : .off) { _ in
                    store.setSize(size, for: widget.id)
                    recompose()
                }
            }))
        }
        children.append(UIAction(title: "Open Chat with \(widget.botName)", image: UIImage(systemName: "bubble.left")) { _ in
            openChat(widget)
        })
        if store.hasRelevance {
            let on = store.smartHub
            children.append(UIAction(title: "Smart Hub", image: UIImage(systemName: "sparkles"), state: on ? .on : .off) { _ in
                setSmart(!on)
            })
        }
        // One order on both platforms (X5): ... Open Chat, Mute <bot>, Remove; destructive last, only Remove red.
        children.append(UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: "Mute \(widget.botName)", image: UIImage(systemName: "speaker.slash")) { _ in
                Task { @MainActor in
                    await store.setMuted(bot: widget.bot, muted: true)
                }
            },
            UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                Task { @MainActor in
                    await store.remove(widget.id)
                }
            },
        ]))
        // The title line: the verdict's reason when a rule placed the tile ("Shown: beans run out in about 3 days").
        // The card draws no avatar (option B, 2026-12-07): the header says whose it is.
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title)\nfrom \(widget.botName)"
        let title = tile.reason.map { "\(name)\nShown: \($0)" } ?? name
        return UIMenu(title: title, children: children)
    }
}
