import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import RelayAppsCore
import RelayApps
import RelayHomeWidgetKit
import UndoUI

// MATTERMOST: Settings › Home Screen widgets (docs/relay-home-widgets.md, review decision 13): the cards bots made for
// the Home Screen, each with its bot; a tap opens Telegram's action sheet: «На экран «Домой»» (the sheet with the steps)
// or «Удалить виджет» (a person DELETE on the server). Telegram's ItemListController, as the other Relay settings screens.

private struct RelayHomeWidgetsListTexts {
    let title: String
    let header: String
    let empty: String
    let footer: String
    let remove: String
    let add: String
    let deleted: String
    let undo: String

    init(russian: Bool) {
        if russian {
            self.title = "Виджеты на экране «Домой»"
            self.header = "ВИДЖЕТЫ БОТОВ"
            self.empty = "Пока нет виджетов. Попросите бота: «сделай виджет на экран «Домой» со статусом посылки»."
            self.footer = "Нажмите на виджет, чтобы добавить его на экран «Домой» или удалить."
            self.remove = "Удалить виджет"
            self.add = "На экран «Домой»"
            self.deleted = "Виджет удалён"
            self.undo = "Отменить"
        } else {
            self.title = "Home Screen Widgets"
            self.header = "BOT WIDGETS"
            self.empty = "No widgets yet. Ask a bot: “make a Home Screen widget with my parcel status”."
            self.footer = "Tap a widget to add it to your Home Screen or delete it."
            self.remove = "Delete Widget"
            self.add = "Add to Home Screen"
            self.deleted = "Widget removed"
            self.undo = "Undo"
        }
    }
}

private final class RelayHomeWidgetsListArguments {
    let open: (RelayHomeItem) -> Void
    let remove: (RelayHomeItem) -> Void

    init(open: @escaping (RelayHomeItem) -> Void, remove: @escaping (RelayHomeItem) -> Void) {
        self.open = open
        self.remove = remove
    }
}

private enum RelayHomeWidgetsListEntry: ItemListNodeEntry {
    case header(String)
    case card(Int, RelayHomeItem, String, Bool)
    case empty(String)
    case footer(String)

    var section: ItemListSectionId {
        return 0
    }

    var stableId: String {
        switch self {
        case .header:
            return "header"
        case let .card(_, item, _, _):
            return "card-" + item.key
        case .empty:
            return "empty"
        case .footer:
            return "footer"
        }
    }

    private var order: Int {
        switch self {
        case .header:
            return 0
        case let .card(index, _, _, _):
            return 1 + index
        case .empty:
            return 100_000
        case .footer:
            return 100_001
        }
    }

    static func <(lhs: RelayHomeWidgetsListEntry, rhs: RelayHomeWidgetsListEntry) -> Bool {
        return lhs.order < rhs.order
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! RelayHomeWidgetsListArguments
        switch self {
        case let .header(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .card(_, item, removeTitle, revealed):
            let content = RelayHomeContent.make(item)
            var title = item.title
            if case let .icon(emoji)? = content.visual {
                title = emoji + " " + title
            }
            let line = content.subtitleLine
            let label = line.isEmpty ? item.botName : item.botName + " · " + line
            _ = removeTitle
            _ = revealed
            return ItemListDisclosureItem(presentationData: presentationData, title: title, label: label, labelStyle: .multilineDetailText, sectionId: self.section, style: .blocks, action: {
                arguments.open(item)
            })
        case let .empty(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .footer(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

@MainActor
func relayHomeWidgetsListController(context: AccountContext) -> ViewController {
    let manager = RelayAppsManager.manager(accountId: context.account.id)
    let store = RelayHomeCardsStore.store(for: manager)
    let itemsPromise = ValuePromise<[RelayHomeItem]>(store.items, ignoreRepeated: true)
    let revealedPromise = ValuePromise<String?>(nil, ignoreRepeated: true)
    let observer = store.addObserver {
        itemsPromise.set(store.items)
    }
    store.pull(reason: "settings")

    var presentSheet: ((ViewController) -> Void)?
    var presentToast: ((ViewController) -> Void)?
    // Toasts whose delete is still pending: leaving the screen commits them (review fix: a popped screen freed its
    // toast before the timer's commit, so the row was gone but the widget never deleted).
    var pendingToasts: [UndoOverlayController] = []
    // A delete waits for Telegram's Undo toast (5 s) before it reaches the server; the row leaves the list at once
    // (rc-2 UX HOME-004: it was deleted with no way back).
    let pendingPromise = ValuePromise<Set<String>>(Set(), ignoreRepeated: true)
    var pending = Set<String>()
    let deleteWithUndo: (RelayHomeItem) -> Void = { item in
        guard let slug = item.slug, !pending.contains(item.key) else {
            return
        }
        pending.insert(item.key)
        pendingPromise.set(pending)
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let texts = RelayHomeWidgetsListTexts(russian: presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru"))
        var settled = false
        let toast = UndoOverlayController(presentationData: presentationData, content: .info(title: texts.deleted, text: item.title, timeout: nil, customUndoText: texts.undo), elevatedLayout: false, action: { action in
            if settled {
                return false
            }
            switch action {
            case .undo:
                settled = true
                pending.remove(item.key)
                pendingPromise.set(pending)
                return true
            case .commit:
                settled = true
                Task { @MainActor in
                    _ = await store.remove(bot: item.bot, slug: slug)
                    pending.remove(item.key)
                    pendingPromise.set(pending)
                }
                return true
            case .info:
                return false
            }
        })
        pendingToasts.append(toast)
        presentToast?(toast)
    }
    let arguments = RelayHomeWidgetsListArguments(open: { item in
        guard let slug = item.slug else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let texts = RelayHomeWidgetsListTexts(russian: presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru"))
        let sheet = ActionSheetController(presentationData: presentationData)
        let dismiss: () -> Void = { [weak sheet] in
            sheet?.dismissAnimated()
        }
        sheet.setItemGroups([
            ActionSheetItemGroup(items: [
                ActionSheetTextItem(title: item.title),
                ActionSheetButtonItem(title: texts.add, action: {
                    dismiss()
                    RelayHomeAddSheet.present(context: context, bot: item.bot, slug: slug)
                }),
                ActionSheetButtonItem(title: texts.remove, color: .destructive, action: {
                    dismiss()
                    deleteWithUndo(item)
                }),
            ]),
            ActionSheetItemGroup(items: [
                ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, action: {
                    dismiss()
                }),
            ]),
        ])
        presentSheet?(sheet)
    }, remove: { item in
        guard let slug = item.slug else {
            return
        }
        _ = slug
        revealedPromise.set(nil)
        deleteWithUndo(item)
    })

    let signal = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, itemsPromise.get(), revealedPromise.get(), pendingPromise.get())
    |> map { presentationData, items, revealed, pending -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let texts = RelayHomeWidgetsListTexts(russian: presentationData.strings.baseLanguageCode.lowercased().hasPrefix("ru"))
        var entries: [RelayHomeWidgetsListEntry] = [.header(texts.header)]
        let ordered = RelayHomePicker.order(items.filter { !pending.contains($0.key) })
        for (index, item) in ordered.enumerated() {
            entries.append(.card(index, item, texts.remove, revealed == item.key))
        }
        entries.append(ordered.isEmpty ? .empty(texts.empty) : .footer(texts.footer))
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(texts.title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true)
        return (controllerState, (listState, arguments))
    }
    let controller = ItemListController(context: context, state: signal)
    presentSheet = { [weak controller] sheet in
        controller?.present(sheet, in: .window(.root))
    }
    presentToast = { [weak controller] toast in
        controller?.present(toast, in: .current)
    }
    // The store is per account and outlives the screen: drop the observer when the list goes away (review fix 15).
    controller.didDisappear = { [weak controller] _ in
        if controller?.navigationController == nil {
            store.removeObserver(observer)
            // An Undo window still open: the delete goes through (`settled` keeps a commit from running twice).
            let toasts = pendingToasts
            pendingToasts = []
            for toast in toasts {
                toast.dismissWithCommitAction()
            }
        }
    }
    return controller
}
