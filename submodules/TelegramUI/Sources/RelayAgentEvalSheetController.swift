import Foundation
import UIKit
import Display
import TelegramPresentationData

/// Relay Agent Browser (`docs/relay-agent-browser.md`): asks the person whether a bot may run the JavaScript it wrote
/// on the page (`RelayAgentSheetController`): the bot, the site, the bot's purpose, the code itself (scrollable,
/// monospaced), what such code can do, and Don't Allow / Run Once / Allow on This Site.
enum RelayAgentEvalAnswer {
    case deny
    case once
    case site
}

final class RelayAgentEvalSheetController: RelayAgentSheetController<RelayAgentEvalAnswer> {
    typealias Answer = RelayAgentEvalAnswer

    private let botName: String
    private let origin: String
    private let purpose: String
    private let code: String
    private let world: String

    private let headerScroll = UIScrollView()
    private let titleLabel = UILabel()
    private let originLabel = UILabel()
    private let purposeLabel = UILabel()
    private let codeView = UITextView()
    private let codeCaption = UILabel()
    private let warningLabel = UILabel()

    init(presentationData: PresentationData, botName: String, origin: String, purpose: String, code: String, world: String) {
        self.botName = botName
        self.origin = origin
        self.purpose = purpose
        self.code = code
        self.world = world
        super.init(presentationData: presentationData, dismissAnswer: .deny)
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadContent() {
        let theme = self.presentationData.theme.actionSheet
        self.cardView.accessibilityIdentifier = "relay-agent-eval-sheet"

        self.titleLabel.text = "Let \(self.botName) run code on this page?"
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textColor = theme.primaryTextColor
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0

        let site = self.origin.components(separatedBy: "://").last ?? self.origin
        self.originLabel.text = site + (self.world == "page" ? " · with access to the site's own scripts" : "")
        self.originLabel.font = .monospacedSystemFont(ofSize: 13.0, weight: .medium)
        self.originLabel.textColor = theme.secondaryTextColor
        self.originLabel.textAlignment = .center
        self.originLabel.numberOfLines = 0

        let purposeText = NSMutableAttributedString(string: "The bot says: ", attributes: [.font: UIFont.systemFont(ofSize: 15.0, weight: .semibold), .foregroundColor: theme.primaryTextColor])
        purposeText.append(NSAttributedString(string: self.purpose, attributes: [.font: UIFont.systemFont(ofSize: 15.0), .foregroundColor: theme.primaryTextColor]))
        self.purposeLabel.attributedText = purposeText
        self.purposeLabel.numberOfLines = 0

        let lines = self.code.split(separator: "\n", omittingEmptySubsequences: false).count
        self.codeCaption.text = "JAVASCRIPT · \(lines) LINE\(lines == 1 ? "" : "S")"
        self.codeCaption.font = .systemFont(ofSize: 12.0, weight: .medium)
        self.codeCaption.textColor = theme.secondaryTextColor

        self.codeView.text = self.code
        self.codeView.font = .monospacedSystemFont(ofSize: 12.0, weight: .regular)
        self.codeView.textColor = theme.inputTextColor
        self.codeView.backgroundColor = theme.inputBackgroundColor
        self.codeView.isEditable = false
        self.codeView.isSelectable = true
        self.codeView.autocorrectionType = .no
        self.codeView.dataDetectorTypes = []
        self.codeView.layer.cornerRadius = 10.0
        self.codeView.layer.cornerCurve = .continuous
        self.codeView.textContainerInset = UIEdgeInsets(top: 8.0, left: 6.0, bottom: 8.0, right: 6.0)
        self.codeView.alwaysBounceVertical = true
        self.codeView.accessibilityIdentifier = "relay-agent-eval-code"

        self.warningLabel.text = "This code can read everything on this page, including what you typed, and act as you on this site."
        self.warningLabel.font = .systemFont(ofSize: 13.0)
        self.warningLabel.textColor = theme.destructiveActionTextColor
        self.warningLabel.numberOfLines = 0

        self.headerScroll.alwaysBounceVertical = false
        self.headerScroll.showsVerticalScrollIndicator = true
        for subview in [self.titleLabel, self.originLabel, self.purposeLabel] {
            self.headerScroll.addSubview(subview)
        }
        self.cardView.addSubview(self.headerScroll)
        self.cardView.addSubview(self.codeCaption)
        self.cardView.addSubview(self.codeView)
        self.cardView.addSubview(self.warningLabel)

        self.addButton("Don't Allow", answer: .deny, weight: .semibold, identifier: "relay-agent-eval-deny")
        self.addButton("Run Once", answer: .once, weight: .regular, identifier: "relay-agent-eval-once")
        self.addButton("Allow on This Site Until I Close the Browser", answer: .site, weight: .regular, identifier: "relay-agent-eval-site")
    }

    override func layoutContent(width inner: CGFloat, available: CGFloat) -> CGFloat {
        // Header (title, site, purpose) scrolls on its own when the purpose is long.
        var y: CGFloat = 0.0
        let titleHeight = ceil(self.titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.titleLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: titleHeight)
        y += titleHeight + 4.0
        let originHeight = ceil(self.originLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.originLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: originHeight)
        y += originHeight + 12.0
        let purposeHeight = ceil(self.purposeLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        self.purposeLabel.frame = CGRect(x: 0.0, y: y, width: inner, height: purposeHeight)
        y += purposeHeight
        let headerContentHeight = y
        self.headerScroll.contentSize = CGSize(width: inner, height: headerContentHeight)

        let captionHeight: CGFloat = 16.0
        let warningHeight = ceil(self.warningLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let fixed: CGFloat = 14.0 + captionHeight + 6.0 + 12.0 + warningHeight
        let codeNatural = ceil(self.codeView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let space = max(120.0, available - fixed)
        let headerHeight = min(headerContentHeight, max(60.0, space * 0.35))
        let codeHeight = max(64.0, min(codeNatural, space - headerHeight))

        var cy: CGFloat = 20.0
        self.headerScroll.frame = CGRect(x: 16.0, y: cy, width: inner, height: headerHeight)
        cy += headerHeight + 14.0
        self.codeCaption.frame = CGRect(x: 18.0, y: cy, width: inner - 4.0, height: captionHeight)
        cy += captionHeight + 6.0
        self.codeView.frame = CGRect(x: 16.0, y: cy, width: inner, height: codeHeight)
        cy += codeHeight + 12.0
        self.warningLabel.frame = CGRect(x: 16.0, y: cy, width: inner, height: warningHeight)
        cy += warningHeight
        return cy - 20.0
    }

    #if DEBUG
    var debugText: String {
        return [self.titleLabel.text ?? "", self.originLabel.text ?? "", self.purposeLabel.attributedText?.string ?? "", "\(self.code.count) chars of code", self.warningLabel.text ?? ""].joined(separator: " | ")
    }
    #endif
}
