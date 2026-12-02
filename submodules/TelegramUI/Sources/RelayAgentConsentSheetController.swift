import Foundation
import UIKit
import Display
import TelegramPresentationData

enum RelayAgentConsentAnswer {
    case deny
    /// Until the browser it drives closes.
    case allow
    /// Saved on the device for this account, until Stop and Forget Permission.
    case always
}

/// Relay Agent Browser (`docs/relay-agent-browser.md`): "Let <bot> use your browser?" (`RelayAgentSheetController`).
/// A tap on Allow allows the bot until the browser closes; touching and holding Allow opens a menu with Always Allow
/// <bot>, which keeps the permission on the device.
final class RelayAgentConsentSheetController: RelayAgentSheetController<RelayAgentConsentAnswer> {
    typealias Answer = RelayAgentConsentAnswer

    static let hint = "Touch and hold Allow to always allow this bot."

    private let botName: String
    private let detail: String
    private let titleLabel = UILabel()
    private let textLabel = UILabel()
    private let hintLabel = UILabel()

    init(presentationData: PresentationData, botName: String, detail: String) {
        self.botName = botName
        self.detail = detail
        super.init(presentationData: presentationData, dismissAnswer: .deny)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadContent() {
        let theme = self.presentationData.theme.actionSheet
        self.cardView.accessibilityIdentifier = "relay-agent-consent-sheet"

        self.titleLabel.text = "Let \(self.botName) use your browser?"
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textColor = theme.primaryTextColor
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0

        self.textLabel.text = self.detail
        self.textLabel.font = .systemFont(ofSize: 15.0)
        self.textLabel.textColor = theme.primaryTextColor
        self.textLabel.textAlignment = .center
        self.textLabel.numberOfLines = 0

        self.hintLabel.text = RelayAgentConsentSheetController.hint
        self.hintLabel.font = .systemFont(ofSize: 13.0)
        self.hintLabel.textColor = theme.secondaryTextColor
        self.hintLabel.textAlignment = .center
        self.hintLabel.numberOfLines = 0

        for label in [self.titleLabel, self.textLabel, self.hintLabel] {
            self.cardView.addSubview(label)
        }

        let allow = self.addButton("Allow", answer: .allow, weight: .semibold, identifier: "relay-agent-consent-allow")
        allow.menu = UIMenu(children: [
            UIAction(title: "Always Allow \(self.botName)", image: UIImage(systemName: "checkmark.shield")) { [weak self] _ in
                self?.answer(.always)
            }
        ])
        allow.showsMenuAsPrimaryAction = false
        self.addButton("Don't Allow", answer: .deny, weight: .regular, identifier: "relay-agent-consent-deny")
    }

    override func layoutContent(width: CGFloat, available: CGFloat) -> CGFloat {
        var y: CGFloat = 20.0
        for (label, gap) in [(self.titleLabel, 8.0), (self.textLabel, 10.0), (self.hintLabel, 0.0)] {
            let height = ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            label.frame = CGRect(x: 16.0, y: y, width: width, height: height)
            y += height + gap
        }
        return y - 20.0
    }

    #if DEBUG
    var debugText: String {
        return [self.titleLabel.text ?? "", self.textLabel.text ?? "", self.hintLabel.text ?? ""].joined(separator: " | ")
    }
    #endif
}
