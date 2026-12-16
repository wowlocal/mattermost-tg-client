import Foundation
import UIKit
import SwiftUI
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import SolidRoundedButtonNode
import PresentationDataUtils
import RelayAppsCore
import RelayApps
import RelayHomeWidgetKit
import RelayHomeWidgetUI

// MATTERMOST: «На экран «Домой»» (docs/relay-home-widgets.md, D3): the widget as it will look and how to add it. iOS
// has no API that adds a widget for the person, so the sheet shows the steps, including Edit Widget (a new Relay widget
// never picks a card by itself: «P0 measurements» in the doc). A Telegram modal (`.modal` presentation: the card sheet
// with drag to dismiss), its navigation bar, and Telegram's solid button.
@MainActor
enum RelayHomeAddSheet {
    static func present(context: AccountContext, bot: String, slug: String) {
        let accountId = context.account.id
        let store = RelayHomeCardsStore.store(for: RelayAppsManager.manager(accountId: accountId))
        let controller = RelayHomeAddSheetController(context: context, bot: bot, slug: slug, item: store.item(bot: bot, slug: slug))
        guard let navigation = context.sharedContext.mainWindow?.viewController as? NavigationController else {
            return
        }
        navigation.pushViewController(controller)
        if store.item(bot: bot, slug: slug) == nil {
            Task { @MainActor in
                await store.pullNow(reason: "add-sheet")
                controller.update(item: store.item(bot: bot, slug: slug))
            }
        }
    }

    struct Strings {
        let russian: Bool

        init(languageCode: String) {
            self.russian = languageCode.lowercased().hasPrefix("ru")
        }

        var title: String { self.russian ? "На экран «Домой»" : "Add to Home Screen" }
        var close: String { self.russian ? "Закрыть" : "Close" }
        var done: String { self.russian ? "Понятно" : "Got It" }
        var lead: String { self.russian ? "Так виджет будет выглядеть на экране «Домой»." : "This is how the widget will look on your Home Screen." }
        var steps: [String] {
            if self.russian {
                return [
                    "Удерживайте палец на пустом месте экрана «Домой».",
                    "Нажмите «Править» → «Добавить виджет».",
                    "Найдите Relay, выберите размер и нажмите «Добавить виджет».",
                    "Удерживайте новый виджет → «Изменить виджет» → «Виджет» и выберите этот.",
                ]
            } else {
                return [
                    "Touch and hold an empty area of your Home Screen.",
                    "Tap Edit → Add Widget.",
                    "Find Relay, choose a size and tap Add Widget.",
                    "Touch and hold the new widget → Edit Widget → Widget, and pick this one.",
                ]
            }
        }
        var missing: String { self.russian ? "Виджет не найден: возможно, бот его удалил." : "Widget not found: the bot may have removed it." }
    }
}

final class RelayHomeAddSheetController: ViewController {
    private let context: AccountContext
    private let bot: String
    private let slug: String
    private var item: RelayHomeItem?
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?

    private var sheetNode: RelayHomeAddSheetNode {
        return self.displayNode as! RelayHomeAddSheetNode
    }

    init(context: AccountContext, bot: String, slug: String, item: RelayHomeItem?) {
        self.context = context
        self.bot = bot
        self.slug = slug
        self.item = item
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        // Telegram's modal sheet header (glass, no bar background or hairline over the blocks background), as its
        // ItemList modals (rc-2 UX HOME-002).
        super.init(navigationBarPresentationData: RelayHomeAddSheetController.barData(self.presentationData))
        self._hasGlassStyle = true
        self.navigationPresentation = .modal
        let strings = RelayHomeAddSheet.Strings(languageCode: self.presentationData.strings.baseLanguageCode)
        self.title = strings.title
        // Telegram's modal close (the glass ✕ of a modal's first screen; rc-2 UX HOME-002), not a text «Close».
        let closeItem = UIBarButtonItem(title: "___close", style: .plain, target: self, action: #selector(self.closePressed))
        closeItem.accessibilityLabel = strings.close
        self.navigationItem.leftBarButtonItem = closeItem
        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else {
                return
            }
            self.presentationData = presentationData
            self.navigationBar?.updatePresentationData(RelayHomeAddSheetController.barData(presentationData), transition: .immediate)
            if self.isNodeLoaded {
                self.sheetNode.update(presentationData: presentationData, item: self.item)
            }
        })
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.presentationDataDisposable?.dispose()
    }

    static func barData(_ presentationData: PresentationData) -> NavigationBarPresentationData {
        return NavigationBarPresentationData(theme: NavigationBarTheme(rootControllerTheme: presentationData.theme, hideBackground: true, hideSeparator: true, edgeEffectColor: presentationData.theme.list.blocksBackgroundColor, style: .glass), strings: NavigationBarStrings(presentationStrings: presentationData.strings))
    }

    override func loadDisplayNode() {
        self.displayNode = RelayHomeAddSheetNode(presentationData: self.presentationData, item: self.item, done: { [weak self] in
            self?.dismiss()
        })
        self.displayNodeDidLoad()
    }

    func update(item: RelayHomeItem?) {
        self.item = item
        if self.isNodeLoaded {
            self.sheetNode.update(presentationData: self.presentationData, item: item)
        }
    }

    @objc private func closePressed() {
        self.dismiss()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.sheetNode.containerLayoutUpdated(layout, navigationHeight: self.navigationLayout(layout: layout).navigationFrame.maxY, transition: transition)
    }
}

final class RelayHomeAddSheetNode: ASDisplayNode {
    private var presentationData: PresentationData
    private var item: RelayHomeItem?
    private let scrollNode = ASScrollNode()
    private let previewNode = ASImageNode()
    private let leadNode = ImmediateTextNode()
    private var stepNodes: [ImmediateTextNode] = []
    private let buttonNode: SolidRoundedButtonNode
    private var validLayout: (ContainerViewLayout, CGFloat)?

    init(presentationData: PresentationData, item: RelayHomeItem?, done: @escaping () -> Void) {
        self.presentationData = presentationData
        self.item = item
        let strings = RelayHomeAddSheet.Strings(languageCode: presentationData.strings.baseLanguageCode)
        self.buttonNode = SolidRoundedButtonNode(title: strings.done, theme: SolidRoundedButtonTheme(theme: presentationData.theme), glass: true, height: 52.0, cornerRadius: 26.0)
        super.init()
        self.backgroundColor = presentationData.theme.list.blocksBackgroundColor
        self.addSubnode(self.scrollNode)
        self.scrollNode.addSubnode(self.previewNode)
        self.scrollNode.addSubnode(self.leadNode)
        self.addSubnode(self.buttonNode)
        self.previewNode.displaysAsynchronously = false
        self.previewNode.contentMode = .center
        self.leadNode.maximumNumberOfLines = 0
        self.leadNode.textAlignment = .center
        self.buttonNode.pressed = {
            done()
        }
        self.rebuildText()
    }

    override func didLoad() {
        super.didLoad()
        self.view.accessibilityIdentifier = "relay-home-sheet"
        self.previewNode.view.accessibilityIdentifier = "relay-home-sheet-preview-m"
        self.previewNode.view.isAccessibilityElement = true
        self.buttonNode.view.accessibilityIdentifier = "relay-home-sheet-done"
        self.scrollNode.view.alwaysBounceVertical = true
        self.scrollNode.view.showsVerticalScrollIndicator = false
    }

    func update(presentationData: PresentationData, item: RelayHomeItem?) {
        self.presentationData = presentationData
        self.item = item
        self.backgroundColor = presentationData.theme.list.blocksBackgroundColor
        self.buttonNode.updateTheme(SolidRoundedButtonTheme(theme: presentationData.theme))
        self.rebuildText()
        if let (layout, navigationHeight) = self.validLayout {
            self.containerLayoutUpdated(layout, navigationHeight: navigationHeight, transition: .immediate)
        }
    }

    private func rebuildText() {
        let strings = RelayHomeAddSheet.Strings(languageCode: self.presentationData.strings.baseLanguageCode)
        let theme = self.presentationData.theme
        self.leadNode.attributedText = NSAttributedString(string: self.item == nil ? strings.missing : strings.lead, font: Font.regular(15.0), textColor: theme.list.freeTextColor)
        for node in self.stepNodes {
            node.removeFromSupernode()
        }
        // A removed card: only its removed state (as Telegram shows a deleted item), no steps to add a widget that
        // cannot show anything, and the button just closes (rc-2 QA HOME-011).
        self.buttonNode.title = self.item == nil ? strings.close : strings.done
        let steps = self.item == nil ? [] : strings.steps
        self.stepNodes = steps.enumerated().map { index, step in
            let node = ImmediateTextNode()
            node.maximumNumberOfLines = 0
            let text = NSMutableAttributedString(string: "\(index + 1). ", attributes: [.font: Font.semibold(16.0), .foregroundColor: theme.list.itemAccentColor])
            text.append(NSAttributedString(string: step, font: Font.regular(16.0), textColor: theme.list.itemPrimaryTextColor))
            node.attributedText = text
            self.scrollNode.addSubnode(node)
            return node
        }
    }

    /// The medium widget, drawn by the extension's own views (so the preview is the widget).
    private func renderPreview(width: CGFloat) -> UIImage? {
        guard #available(iOS 17.0, *) else {
            return nil
        }
        let sizes = RelayHomeStore.shared()?.readSizes()
        let size = sizes?.size(family: "systemMedium") ?? RelayHomeSizes.fallback(family: "systemMedium", screenWidth: Double(width))
        let state: RelayHomeWidgetState = self.item.map { .item($0, picture: RelayHomePicture(light: nil, dark: nil, takenAt: nil)) } ?? .removed
        let lang = self.presentationData.strings.baseLanguageCode
        let dark = self.presentationData.theme.overallDarkAppearance
        // Layout runs on the main thread (the node's view is loaded); ImageRenderer is main-actor.
        return MainActor.assumeIsolated {
            let view = RelayHomePreview(state: state, lang: lang, family: .systemMedium, size: CGSize(width: size.width, height: size.height))
                .environment(\.colorScheme, dark ? .dark : .light)
                .padding(12)
            let renderer = ImageRenderer(content: view)
            renderer.scale = UIScreen.main.scale
            return renderer.uiImage
        }
    }

    func containerLayoutUpdated(_ layout: ContainerViewLayout, navigationHeight: CGFloat, transition: ContainedViewLayoutTransition) {
        self.validLayout = (layout, navigationHeight)
        let sideInset: CGFloat = 16.0 + layout.safeInsets.left
        let width = layout.size.width
        let contentWidth = min(width - sideInset * 2.0, 480.0)
        let left = floor((width - contentWidth) / 2.0)

        let buttonHeight = self.buttonNode.updateLayout(width: contentWidth, transition: transition)
        let bottomInset = max(layout.intrinsicInsets.bottom, 16.0)
        let buttonFrame = CGRect(x: left, y: layout.size.height - bottomInset - buttonHeight, width: contentWidth, height: buttonHeight)
        transition.updateFrame(node: self.buttonNode, frame: buttonFrame)

        transition.updateFrame(node: self.scrollNode, frame: CGRect(x: 0.0, y: navigationHeight, width: width, height: buttonFrame.minY - 12.0 - navigationHeight))

        var y: CGFloat = 20.0
        if let image = self.renderPreview(width: width) {
            self.previewNode.image = image
            let size = image.size
            self.previewNode.frame = CGRect(x: floor((width - size.width) / 2.0), y: y, width: size.width, height: size.height)
            self.previewNode.view.accessibilityLabel = self.item.map { $0.title + ", " + RelayHomeContent.make($0).line } ?? ""
            y += size.height + 12.0
        }
        let leadSize = self.leadNode.updateLayout(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
        self.leadNode.frame = CGRect(x: floor((width - leadSize.width) / 2.0), y: y, width: leadSize.width, height: leadSize.height)
        y += leadSize.height + 20.0
        for node in self.stepNodes {
            let size = node.updateLayout(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
            node.frame = CGRect(x: left, y: y, width: size.width, height: size.height)
            y += size.height + 12.0
        }
        self.scrollNode.view.contentSize = CGSize(width: width, height: y + 8.0)
    }
}
