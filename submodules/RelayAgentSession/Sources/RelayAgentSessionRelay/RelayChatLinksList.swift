import Foundation
import UIKit
import SwiftSignalKit
import Display
import TelegramPresentationData
import AccountContext
import ItemListUI
import BrowserUI
import RelayAgentSession
import RelayBrowserKit

// The start page's «Все» under «Из ваших чатов» (pipeline BROW-049): every link people sent in the person's chats,
// newest first, as Telegram's own list screen: ItemListController in Telegram's modal presentation, its navigation
// bar and «Done» (bold, accent colour), ItemList rows (Telegram's heights, insets and separators, theme colours).
// It replaced a UITableViewController in a UINavigationController in a UIKit sheet with the system ✓.

private final class RelayChatLinksArguments {
    let open: (String) -> Void

    init(open: @escaping (String) -> Void) {
        self.open = open
    }
}

private enum RelayChatLinksSection: Int32 {
    case links
}

private enum RelayChatLinksEntry: ItemListNodeEntry {
    case link(index: Int32, url: String, title: String, detail: String)
    case empty(String)

    var section: ItemListSectionId {
        return RelayChatLinksSection.links.rawValue
    }

    var stableId: Int32 {
        switch self {
        case let .link(index, _, _, _):
            return index
        case .empty:
            return -1
        }
    }

    static func <(lhs: RelayChatLinksEntry, rhs: RelayChatLinksEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func ==(lhs: RelayChatLinksEntry, rhs: RelayChatLinksEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.link(lIndex, lUrl, lTitle, lDetail), .link(rIndex, rUrl, rTitle, rDetail)):
            return lIndex == rIndex && lUrl == rUrl && lTitle == rTitle && lDetail == rDetail
        case let (.empty(a), .empty(b)):
            return a == b
        default:
            return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayChatLinksArguments
        switch self {
        case let .link(_, url, title, detail):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: RelayStartPageView.siteBadgeImage(url: url, size: 29.0), title: title, label: detail, labelStyle: .multilineDetailText, sectionId: self.section, style: .blocks, disclosureStyle: .arrow, action: {
                arguments.open(url)
            })
        case let .empty(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

/// Presents the list over `screen` (Telegram's modal push, as the browser's own bookmarks list is pushed) and returns how to close it and whether it is still shown.
func relayPresentChatLinksList(context: AccountContext, from screen: ViewController, links: [StartPageModel.ChatLink], strings: AgentStrings, open: @escaping (String) -> Void) -> (dismiss: () -> Void, isShown: () -> Bool) {
    var dismissImpl: (() -> Void)?
    let arguments = RelayChatLinksArguments(open: { url in
        dismissImpl?()
        open(url)
    })
    let now = Date().timeIntervalSince1970
    var entries: [RelayChatLinksEntry] = []
    for (index, link) in links.enumerated() {
        entries.append(.link(index: Int32(index), url: link.url, title: link.title, detail: strings.chatLinkDetail(link, now: now)))
    }
    if entries.isEmpty {
        entries.append(.empty(strings.noChatLinks))
    }
    let signal = context.sharedContext.presentationData
    |> deliverOnMainQueue
    |> map { presentationData -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text(strings.fromYourChatsTitle),
            leftNavigationButton: nil,
            rightNavigationButton: ItemListNavigationButton(content: .text(presentationData.strings.Common_Done), style: .bold, enabled: true, action: {
                dismissImpl?()
            }),
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: false)
        return (controllerState, (listState, arguments))
    }
    let controller = ItemListController(context: context, state: signal, tabBarItem: nil)
    controller.navigationPresentation = .modal
    controller.didAppear = { [weak controller] _ in
        controller?.view.accessibilityIdentifier = "relay-start-chats-list"
    }
    dismissImpl = { [weak controller] in
        controller?.dismiss()
    }
    screen.push(controller)
    return (dismiss: { [weak controller] in
        controller?.dismiss()
    }, isShown: { [weak controller] in
        return controller?.navigationController != nil
    })
}
