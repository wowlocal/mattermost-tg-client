import Foundation
import UIKit

/// A Hub tile's long-press menu (docs/relay-nav-activity-hub.md §5.3), shared by the chat list's inline Hub and the
/// panel: relevance choices, Move to Top, Size, Open Chat, Smart Hub (the switch moved here from a row of the Hub,
/// the owner's TestFlight 32304 feedback), Mute <bot>, Remove.
@MainActor
public enum RelayHubTileMenu {
    /// The inline Hub's card menu (the same on Android): Always Show (Smart Hub on) or Move to Top, Open Chat,
    /// Mute <bot>, Smart Hub ✓, Remove.
    public static func makeCompact(tile: RelayHubTile, store: RelayHubStore, recompose: @escaping () -> Void, openChat: @escaping (RelayHubWidget) -> Void, setSmart: @escaping (Bool) -> Void) -> UIMenu {
        let widget = tile.widget
        var children: [UIMenuElement] = []
        if store.hasRelevance, store.smartHub {
            let pinned = store.isPinned(widget.id)
            children.append(UIAction(title: pinned ? "Stop Always Showing" : "Always Show", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { _ in
                store.setAlwaysShow(widget.id, !pinned)
                recompose()
            })
        } else {
            children.append(UIAction(title: "Move to Top", image: UIImage(systemName: "arrow.up.to.line")) { _ in
                store.moveToTop(widget.id)
                recompose()
            })
        }
        children.append(UIAction(title: "Open Chat with \(widget.botName)", image: UIImage(systemName: "bubble.left")) { _ in
            openChat(widget)
        })
        children.append(UIAction(title: "Mute \(widget.botName)", image: UIImage(systemName: "speaker.slash")) { _ in
            Task { @MainActor in
                await store.setMuted(bot: widget.bot, muted: true)
            }
        })
        if store.hasRelevance {
            let on = store.smartHub
            children.append(UIAction(title: "Smart Hub", image: UIImage(systemName: "sparkles"), state: on ? .on : .off) { _ in
                setSmart(!on)
            })
        }
        children.append(UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                Task { @MainActor in
                    await store.remove(widget.id)
                }
            },
        ]))
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title) · \(widget.botName)"
        let title = tile.reason.map { "\(name)\nShown: \($0)" } ?? name
        return UIMenu(title: title, children: children)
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
        let name = "\(widget.title.isEmpty ? widget.slug : widget.title) · \(widget.botName)"
        let title = tile.reason.map { "\(name)\nShown: \($0)" } ?? name
        return UIMenu(title: title, children: children)
    }
}
