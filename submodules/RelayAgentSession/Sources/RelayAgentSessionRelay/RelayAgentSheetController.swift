import Foundation
import UIKit
import AsyncDisplayKit
import Display
import TelegramPresentationData
import RelayAgentSession

/// Relay's shell for the agent session's sheets (`AgentSheetView`: the permission and code cards): a Telegram
/// `ViewController` over the whole window, presented on the root like Telegram's action sheets. The card draws and
/// animates itself; the shell gives it the window's geometry (safe area, status bar, keyboard) and goes away when the
/// card is answered.
final class RelayAgentSheetController: ViewController {
    private let sheet: AgentSheetView

    init(sheet: AgentSheetView) {
        self.sheet = sheet
        super.init(navigationBarPresentationData: nil)
        self.blocksBackgroundWhenInOverlay = true
        self.statusBar.statusBarStyle = .Ignore
        sheet.onFinished = { [weak self] in
            self?.presentingViewController?.dismiss(animated: false, completion: nil)
        }
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadDisplayNode() {
        self.sheet.load()
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()
        self.displayNode.view.addSubview(self.sheet)
        // The otter keeps above the card's buttons (CLOU-004: it sat on the cloud Watch's «Взять управление» and
        // «Стоп»), as above the tab bar and the browser's bars.
        RelayBottomChrome.register(self.sheet.buttonArea)
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.sheet.frame = CGRect(origin: .zero, size: layout.size)
        // Above the keyboard should one be up after all (it was put away when the sheet appeared).
        let bottomInset = max(layout.intrinsicInsets.bottom, layout.safeInsets.bottom, layout.inputHeight ?? 0.0) + 8.0
        let topLimit = max(layout.statusBarHeight ?? 0.0, layout.safeInsets.top) + 12.0
        let sideInset: CGFloat = 8.0 + max(layout.safeInsets.left, layout.safeInsets.right)
        self.sheet.layout(size: layout.size, sideInset: sideInset, bottomInset: bottomInset, topLimit: topLimit)
    }

    override func dismiss(completion: (() -> Void)? = nil) {
        self.sheet.dismissUnanswered()
        self.presentingViewController?.dismiss(animated: false, completion: completion)
    }
}

extension AgentSheetTheme {
    /// The colours of Relay's action sheets.
    init(presentationTheme: PresentationTheme) {
        let theme = presentationTheme.actionSheet
        self.init(
            dim: theme.dimColor,
            card: theme.opaqueItemBackgroundColor,
            separator: theme.opaqueItemSeparatorColor,
            accent: theme.controlAccentColor,
            primaryText: theme.primaryTextColor,
            secondaryText: theme.secondaryTextColor,
            inputText: theme.inputTextColor,
            inputBackground: theme.inputBackgroundColor,
            destructive: theme.destructiveActionTextColor
        )
    }
}
