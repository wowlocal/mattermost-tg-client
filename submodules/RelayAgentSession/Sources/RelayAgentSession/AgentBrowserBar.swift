import Foundation
import UIKit

/// Over the web view while a command acts on the page: swallows the person's touches so they cannot race the agent,
/// and reports them (the bar then shows a hint). The browser's header, the bar and the system's gestures are not
/// under it.
public final class RelayAgentBrowserCover: UIView {
    public var onTouch: (() -> Void)?

    /// A layer that draws nothing gets no real touches (CLAUDE.md, "iOS 26/27 windows and touch delivery"):
    /// transparent contents make the cover hit-testable without drawing.
    private static let transparentImage: CGImage? = {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: CGSize(width: 1.0, height: 1.0), format: format).image { _ in }.cgImage
    }()

    public init(frame: CGRect, botName: String) {
        super.init(frame: frame)
        self.layer.contents = RelayAgentBrowserCover.transparentImage
        self.accessibilityIdentifier = "relay-agent-browser-cover"
        self.isAccessibilityElement = true
        self.accessibilityLabel = "\(botName) is working on this page"
        self.accessibilityHint = "Tap Take over on the bar to use the page yourself."
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        self.onTouch?()
    }
}

/// "<Bot> is using this page · Take over · Stop"; while the bot handed the page over, its request and "Done"; while
/// the person took it over, "You have the page · Give back". Touching and holding Stop offers Stop and Forget
/// Permission when the bot is always allowed.
public final class RelayAgentBrowserBar: UIView {
    public var onStop: ((_ forget: Bool) -> Void)?
    public var onDone: (() -> Void)?
    public var onTakeOver: (() -> Void)?
    public var onGiveBack: (() -> Void)?
    /// ⌄: the page goes back offscreen and the agent goes on (docs/relay-agent-offscreen.md, "Watching").
    public var onMinimize: (() -> Void)?
    /// Shows ⌄ (the agent's page while the person watches it offscreen-style).
    public var showsMinimize = false {
        didSet {
            self.minimizeButton.isHidden = !self.showsMinimize
        }
    }

    private enum Mode {
        case driving
        case handedOver
        case personHasPage
    }

    private var name: String
    private var mode = Mode.driving
    private let titleLabel = UILabel()
    private let activityLabel = UILabel()
    private let takeOverButton = UIButton(type: .system)
    private let giveBackButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let minimizeButton = UIButton(type: .system)
    private let dot = UIView()
    /// "Can run its own code on <site>" while a site grant covers the page.
    private let codeLabel = UILabel()
    /// Above the bar for a moment after a touch on the cover.
    private let hintView = UIView()
    private let hintLabel = UILabel()
    private var hintGeneration = 0

    private static let accent = UIColor(red: 0.16, green: 0.67, blue: 0.93, alpha: 1.0)

    public init(name: String) {
        self.name = name
        super.init(frame: .zero)
        self.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        self.layer.cornerRadius = 18.0
        self.layer.cornerCurve = .continuous
        self.accessibilityIdentifier = "relay-agent-browser-bar"

        self.dot.backgroundColor = RelayAgentBrowserBar.accent
        self.dot.layer.cornerRadius = 4.0
        self.titleLabel.font = .systemFont(ofSize: 14.0, weight: .semibold)
        self.titleLabel.textColor = .white
        self.titleLabel.numberOfLines = 2
        self.activityLabel.font = .systemFont(ofSize: 12.0)
        self.activityLabel.textColor = UIColor(white: 1.0, alpha: 0.7)
        self.activityLabel.numberOfLines = 3

        func configure(_ button: UIButton, _ title: String, _ color: UIColor, _ identifier: String, _ action: @escaping () -> Void) {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .semibold)
            button.tintColor = color
            button.accessibilityIdentifier = identifier
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        }
        configure(self.takeOverButton, "Take over", RelayAgentBrowserBar.accent, "relay-agent-browser-take-over", { [weak self] in self?.onTakeOver?() })
        configure(self.giveBackButton, "Give back", RelayAgentBrowserBar.accent, "relay-agent-browser-give-back", { [weak self] in self?.onGiveBack?() })
        configure(self.doneButton, "Done", RelayAgentBrowserBar.accent, "relay-agent-browser-done", { [weak self] in self?.onDone?() })
        configure(self.stopButton, "Stop", UIColor(red: 1.0, green: 0.42, blue: 0.4, alpha: 1.0), "relay-agent-browser-stop", { [weak self] in self?.onStop?(false) })
        self.stopButton.showsMenuAsPrimaryAction = false
        self.minimizeButton.setImage(UIImage(systemName: "chevron.down"), for: .normal)
        self.minimizeButton.tintColor = .white
        self.minimizeButton.accessibilityIdentifier = "relay-agent-browser-minimize"
        self.minimizeButton.accessibilityLabel = "Hide the page; the agent goes on"
        self.minimizeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.minimizeButton.setContentHuggingPriority(.required, for: .horizontal)
        self.minimizeButton.isHidden = true
        self.minimizeButton.addAction(UIAction { [weak self] _ in self?.onMinimize?() }, for: .touchUpInside)

        self.codeLabel.font = .systemFont(ofSize: 12.0, weight: .semibold)
        self.codeLabel.textColor = UIColor(red: 1.0, green: 0.72, blue: 0.3, alpha: 1.0)
        self.codeLabel.numberOfLines = 2
        self.codeLabel.isHidden = true
        self.codeLabel.accessibilityIdentifier = "relay-agent-browser-code-grant"

        let texts = UIStackView(arrangedSubviews: [self.titleLabel, self.codeLabel, self.activityLabel])
        texts.axis = .vertical
        texts.spacing = 2.0
        let row = UIStackView(arrangedSubviews: [self.dot, texts, self.takeOverButton, self.giveBackButton, self.doneButton, self.stopButton, self.minimizeButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10.0
        row.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(row)

        self.hintView.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        self.hintView.layer.cornerRadius = 14.0
        self.hintView.layer.cornerCurve = .continuous
        self.hintView.alpha = 0.0
        self.hintView.isUserInteractionEnabled = false
        self.hintView.translatesAutoresizingMaskIntoConstraints = false
        self.hintView.accessibilityIdentifier = "relay-agent-browser-hint"
        self.hintLabel.font = .systemFont(ofSize: 13.0, weight: .medium)
        self.hintLabel.textColor = .white
        self.hintLabel.numberOfLines = 2
        self.hintLabel.textAlignment = .center
        self.hintLabel.translatesAutoresizingMaskIntoConstraints = false
        self.hintView.addSubview(self.hintLabel)
        self.addSubview(self.hintView)

        NSLayoutConstraint.activate([
            self.dot.widthAnchor.constraint(equalToConstant: 8.0),
            self.dot.heightAnchor.constraint(equalToConstant: 8.0),
            row.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 14.0),
            row.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -12.0),
            row.topAnchor.constraint(equalTo: self.topAnchor, constant: 10.0),
            row.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -10.0),
            self.hintView.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.hintView.widthAnchor.constraint(lessThanOrEqualTo: self.widthAnchor),
            self.hintView.bottomAnchor.constraint(equalTo: self.topAnchor, constant: -8.0),
            self.hintLabel.leadingAnchor.constraint(equalTo: self.hintView.leadingAnchor, constant: 14.0),
            self.hintLabel.trailingAnchor.constraint(equalTo: self.hintView.trailingAnchor, constant: -14.0),
            self.hintLabel.topAnchor.constraint(equalTo: self.hintView.topAnchor, constant: 8.0),
            self.hintLabel.bottomAnchor.constraint(equalTo: self.hintView.bottomAnchor, constant: -8.0)
        ])
        self.showDriving()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func update(name: String) {
        self.name = name
        if self.mode == .driving {
            self.titleLabel.text = "\(name) is using this page"
        }
    }

    public func update(activity: String) {
        guard self.mode == .driving else { return }
        self.activityLabel.text = activity
        self.activityLabel.isHidden = activity.isEmpty
    }

    /// The line that says the bot can run its own code here without asking, or nil.
    public func update(codeGrant line: String?) {
        if let line {
            self.codeLabel.text = line
            self.codeLabel.isHidden = false
        } else {
            self.codeLabel.text = nil
            self.codeLabel.isHidden = true
        }
    }

    /// Whether Stop offers Stop and Forget Permission on touch and hold (the bot is always allowed).
    public func update(forgettable: Bool) {
        self.stopButton.menu = forgettable ? UIMenu(children: [
            UIAction(title: "Stop and Forget Permission", image: UIImage(systemName: "xmark.shield"), attributes: .destructive) { [weak self] _ in
                self?.onStop?(true)
            }
        ]) : nil
    }

    public func showDriving() {
        self.mode = .driving
        self.titleLabel.text = "\(self.name) is using this page"
        self.activityLabel.text = ""
        self.activityLabel.isHidden = true
        self.setButtons(takeOver: true, giveBack: false, done: false)
    }

    public func showHandOver(reason: String) {
        self.mode = .handedOver
        self.titleLabel.text = "\(self.name) handed you the page"
        self.activityLabel.text = reason + "\nTap Done when you're finished."
        self.activityLabel.isHidden = false
        self.setButtons(takeOver: false, giveBack: false, done: true)
    }

    /// `refused`: the bot's commands turned away meanwhile (it is told when the person gives the page back).
    public func showPersonHasPage(refused: Int) {
        self.mode = .personHasPage
        self.titleLabel.text = "You have the page"
        let requests = refused == 0 ? "" : " · it asked \(refused) time\(refused == 1 ? "" : "s")"
        self.activityLabel.text = "\(self.name) waits until you give it back\(requests)."
        self.activityLabel.isHidden = false
        self.setButtons(takeOver: false, giveBack: true, done: false)
    }

    private func setButtons(takeOver: Bool, giveBack: Bool, done: Bool) {
        self.takeOverButton.isHidden = !takeOver
        self.giveBackButton.isHidden = !giveBack
        self.doneButton.isHidden = !done
        if !takeOver {
            self.hideHint()
        }
    }

    /// A line above the bar for a few seconds.
    public func showHint(_ text: String) {
        self.hintLabel.text = text
        self.hintGeneration += 1
        let generation = self.hintGeneration
        UIView.animate(withDuration: 0.2) {
            self.hintView.alpha = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.hintGeneration == generation else { return }
            self.hideHint()
        }
    }

    private func hideHint() {
        UIView.animate(withDuration: 0.3) {
            self.hintView.alpha = 0.0
        }
    }

    public var debugText: String {
        let buttons = [(self.takeOverButton, "[Take over]"), (self.giveBackButton, "[Give back]"), (self.doneButton, "[Done]")].filter { !$0.0.isHidden }.map(\.1)
        return ([self.titleLabel.text ?? "", self.codeLabel.isHidden ? "" : (self.codeLabel.text ?? ""), self.activityLabel.isHidden ? "" : (self.activityLabel.text ?? "")] + buttons + [self.stopButton.menu == nil ? "[Stop]" : "[Stop (hold: Forget)]", self.hintView.alpha > 0.0 ? "hint: \(self.hintLabel.text ?? "")" : ""]).filter { !$0.isEmpty }.joined(separator: " | ")
    }
}
