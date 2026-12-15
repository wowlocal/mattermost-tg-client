import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

// The task list and the "more" pill (docs/relay-agent-tasks.md, "The chip and the list"): with two tasks or more the
// chip's tap opens a list anchored to it, one row per task (its thumbnail, "<bot> · <title>", "<site> · <activity>",
// the dot, the Awake glyph), each with a menu (Watch, Take over, Stop, and for an always-allowed bot "Stop all of
// <bot>'s tasks and forget"), and a footer, "Stop all". While the person watches a task, a small pill names the others.

/// Where the list hangs: from the chip, or from the "more" pill while a task is watched.
public enum AgentTaskListAnchor {
    case chip
    case pill
}

/// One row of the list.
public struct AgentPresenceRow {
    public var state: AgentPresenceState
    public var thumbnail: UIImage?
    public var watched: Bool

    public init(state: AgentPresenceState, thumbnail: UIImage?, watched: Bool) {
        self.state = state
        self.thumbnail = thumbnail
        self.watched = watched
    }
}

/// The list: a card with the rows and the footer. A modal container for VoiceOver (escape closes it).
final class AgentTaskListView: UIView {
    var onRow: ((String, AgentPresenceMenuAction) -> Void)?
    var onStopAll: (() -> Void)?
    var onEscape: (() -> Void)?
    private var rows: [AgentTaskRowView] = []
    private let footer = UIButton(type: .system)
    private let separator = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Opaque: the list is modal, nothing under it should show through.
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.14, alpha: 1.0) : UIColor(white: 1.0, alpha: 1.0) }
        self.isOpaque = true
        self.layer.cornerRadius = 18.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.22
        self.layer.shadowRadius = 16.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 6.0)
        self.accessibilityIdentifier = "relay-agent-task-list"
        self.accessibilityViewIsModal = true
        self.separator.backgroundColor = .separator
        self.addSubview(self.separator)
        var configuration = UIButton.Configuration.plain()
        configuration.title = AgentStrings(AgentBrowserSession.chromeLanguage).stopAll
        configuration.baseForegroundColor = .systemRed
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 15.0, weight: .semibold)
            return attributes
        }
        self.footer.configuration = configuration
        self.footer.accessibilityIdentifier = "relay-agent-task-list-stop-all"
        self.footer.addAction(UIAction { [weak self] _ in self?.onStopAll?() }, for: .touchUpInside)
        self.addSubview(self.footer)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func accessibilityPerformEscape() -> Bool {
        self.onEscape?()
        return true
    }

    func update(_ rows: [AgentPresenceRow]) {
        if let strings = rows.first?.state.strings, self.footer.configuration?.title != strings.stopAll {
            self.footer.configuration?.title = strings.stopAll
        }
        // Rows are kept by key, so a row's thumbnail and its menu survive an update.
        var kept: [AgentTaskRowView] = []
        for row in rows {
            let view = self.rows.first { $0.key == row.state.key } ?? {
                let view = AgentTaskRowView()
                view.onAction = { [weak self] key, action in
                    self?.onRow?(key, action)
                }
                self.addSubview(view)
                return view
            }()
            view.update(row)
            kept.append(view)
        }
        for view in self.rows where !kept.contains(where: { $0 === view }) {
            view.removeFromSuperview()
        }
        self.rows = kept
        self.setNeedsLayout()
    }

    func setThumbnail(key: String, image: UIImage) {
        self.rows.first { $0.key == key }?.setThumbnail(image)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        return CGSize(width: size.width, height: 8.0 + CGFloat(self.rows.count) * 64.0 + 1.0 + 48.0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var y: CGFloat = 8.0
        for row in self.rows {
            row.frame = CGRect(x: 0.0, y: y, width: self.bounds.width, height: 64.0)
            y += 64.0
        }
        self.separator.frame = CGRect(x: 16.0, y: y, width: self.bounds.width - 32.0, height: 1.0 / UIScreen.main.scale)
        self.footer.frame = CGRect(x: 0.0, y: y + 1.0, width: self.bounds.width, height: 46.0)
    }

    var debugText: String {
        return self.rows.map { $0.debugText }.joined(separator: " / ")
    }
}

/// One task in the list. Tap: watch. Its ⋯ (and touch and hold): the menu.
final class AgentTaskRowView: UIControl {
    var onAction: ((String, AgentPresenceMenuAction) -> Void)?
    private(set) var key = ""
    private var rowState = AgentPresenceState(botName: "")
    private let thumbnail = UIImageView()
    private let dot = UIView()
    private let titleLabel = UILabel()
    private let siteLabel = UILabel()
    private let awakeView = UIImageView(image: UIImage(systemName: "bolt.fill"))
    private let menuButton = UIButton(type: .system)
    /// The row's menu, built when it opens (RelayMenus keeps the handlers of the menu shown).
    private var makeMenu: (() -> UIMenu?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.thumbnail.contentMode = .scaleAspectFill
        self.thumbnail.clipsToBounds = true
        self.thumbnail.layer.cornerRadius = 6.0
        self.thumbnail.backgroundColor = .tertiarySystemFill
        self.thumbnail.isUserInteractionEnabled = false
        self.addSubview(self.thumbnail)
        self.dot.layer.cornerRadius = 4.0
        self.dot.isUserInteractionEnabled = false
        self.addSubview(self.dot)
        self.titleLabel.font = .systemFont(ofSize: 15.0, weight: .semibold)
        self.titleLabel.textColor = .label
        self.siteLabel.font = .systemFont(ofSize: 13.0)
        self.siteLabel.textColor = .secondaryLabel
        self.addSubview(self.titleLabel)
        self.addSubview(self.siteLabel)
        self.awakeView.tintColor = .systemOrange
        self.awakeView.contentMode = .scaleAspectFit
        self.awakeView.isHidden = true
        self.addSubview(self.awakeView)
        self.menuButton.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        // Telegram's context menu from the button (RelayMenus; QA B21); UIKit's button menu in the Relay Lab.
        self.menuButton.showsMenuAsPrimaryAction = RelayMenus.present == nil
        self.menuButton.addAction(UIAction { [weak self] _ in
            guard let self, RelayMenus.present != nil else { return }
            RelayMenus.showFromButton(self.menuButton) { [weak self] in
                return self?.makeMenu?()
            }
        }, for: .touchUpInside)
        self.menuButton.accessibilityLabel = AgentStrings(AgentBrowserSession.chromeLanguage).more
        self.addSubview(self.menuButton)
        self.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onAction?(self.key, .watch)
        }, for: .touchUpInside)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityHint = AgentStrings(AgentBrowserSession.chromeLanguage).doubleTapToWatch
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(_ row: AgentPresenceRow) {
        self.rowState = row.state
        self.key = row.state.key
        self.accessibilityIdentifier = "relay-agent-task-row-\(row.state.key)"
        self.menuButton.accessibilityIdentifier = "relay-agent-task-row-menu-\(row.state.key)"
        self.menuButton.accessibilityLabel = row.state.strings.more
        self.accessibilityHint = row.state.strings.doubleTapToWatch
        self.titleLabel.text = row.state.label + (row.watched ? row.state.strings.watchingSuffix : "")
        if row.state.inCloud {
            self.titleLabel.attributedText = row.state.attributedLabel(row.state.label, font: self.titleLabel.font, color: self.titleLabel.textColor)
        }
        self.siteLabel.text = row.state.siteLine
        self.siteLabel.textColor = row.state.attention != nil ? self.tintColor : .secondaryLabel
        self.dot.backgroundColor = row.state.attention != nil ? self.tintColor : (row.state.working ? .systemBlue : .systemGray)
        self.awakeView.isHidden = !row.state.awake
        if let image = row.thumbnail {
            self.thumbnail.image = image
        }
        self.accessibilityLabel = row.state.rowAccessibilityLabel
        let key = row.state.key
        if row.state.inCloud {
            let state = row.state
            self.makeMenu = { [weak self] in
                return UIMenu(children: state.cloudMenuActions { [weak self] action in self?.onAction?(key, action) })
            }
            self.menuButton.menu = RelayMenus.present == nil ? self.makeMenu?() : nil
            self.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: row.state.strings.watch) { [weak self] _ in self?.onAction?(key, .watch); return true },
                UIAccessibilityCustomAction(name: row.state.strings.bringBack) { [weak self] _ in self?.onAction?(key, .bringBack); return true },
                UIAccessibilityCustomAction(name: row.state.strings.stop) { [weak self] _ in self?.onAction?(key, .stop); return true }
            ]
            self.setNeedsLayout()
            return
        }
        let state = row.state
        self.makeMenu = { [weak self] in
            var actions: [UIAction] = [
                RelayMenus.action(title: state.strings.watch, image: UIImage(systemName: "eye")) { [weak self] in self?.onAction?(key, .watch) },
                RelayMenus.action(title: state.strings.takeOver, image: UIImage(systemName: "hand.raised")) { [weak self] in self?.onAction?(key, .takeOver) },
                RelayMenus.action(title: state.strings.stop, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { [weak self] in self?.onAction?(key, .stop) }
            ]
            if state.forgettable {
                actions.append(RelayMenus.action(title: state.strings.stopAllOf(state.botName), image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { [weak self] in self?.onAction?(key, .stopAndForget) })
            }
            return UIMenu(children: actions)
        }
        self.menuButton.menu = RelayMenus.present == nil ? self.makeMenu?() : nil
        var custom = [
            UIAccessibilityCustomAction(name: row.state.strings.watch) { [weak self] _ in self?.onAction?(key, .watch); return true },
            UIAccessibilityCustomAction(name: row.state.strings.takeOver) { [weak self] _ in self?.onAction?(key, .takeOver); return true },
            UIAccessibilityCustomAction(name: row.state.strings.stop) { [weak self] _ in self?.onAction?(key, .stop); return true }
        ]
        if row.state.forgettable {
            custom.append(UIAccessibilityCustomAction(name: row.state.strings.stopAllOf(row.state.botName)) { [weak self] _ in self?.onAction?(key, .stopAndForget); return true })
        }
        self.accessibilityCustomActions = custom
        self.setNeedsLayout()
    }

    func setThumbnail(_ image: UIImage) {
        self.thumbnail.image = image
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.thumbnail.frame = CGRect(x: 14.0, y: 8.0, width: 36.0, height: 48.0)
        self.dot.frame = CGRect(x: 60.0, y: 17.0, width: 8.0, height: 8.0)
        let trailing: CGFloat = 44.0 + (self.rowState.awake ? 22.0 : 0.0)
        self.titleLabel.frame = CGRect(x: 74.0, y: 11.0, width: bounds.width - 74.0 - trailing, height: 20.0)
        self.siteLabel.frame = CGRect(x: 60.0, y: 33.0, width: bounds.width - 60.0 - trailing, height: 18.0)
        self.awakeView.frame = CGRect(x: bounds.width - 44.0 - 20.0, y: (bounds.height - 16.0) / 2.0, width: 16.0, height: 16.0)
        self.menuButton.frame = CGRect(x: bounds.width - 44.0, y: (bounds.height - 44.0) / 2.0, width: 40.0, height: 44.0)
    }

    var debugText: String {
        return "\(self.titleLabel.text ?? "") — \(self.siteLabel.text ?? "") [\(self.rowState.stateWord)]"
    }
}

/// "2 more" while the person watches a task: tap for the list. The accent dot when one of them needs the person.
final class AgentMorePill: UIControl {
    private let label = UILabel()
    private let dot = UIView()
    private var accent = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.2, alpha: 0.96) : UIColor(white: 1.0, alpha: 0.97) }
        self.layer.cornerRadius = 15.0
        self.layer.cornerCurve = .continuous
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.16
        self.layer.shadowRadius = 6.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 2.0)
        self.accessibilityIdentifier = "relay-agent-more-pill"
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityHint = AgentStrings(AgentBrowserSession.chromeLanguage).morePillHint
        self.label.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.label.textColor = .label
        self.label.isUserInteractionEnabled = false
        self.addSubview(self.label)
        self.dot.layer.cornerRadius = 4.0
        self.dot.isUserInteractionEnabled = false
        self.addSubview(self.dot)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(count: Int, accent: Bool, strings: AgentStrings) {
        self.accent = accent
        self.label.text = strings.moreTasks(count)
        self.dot.backgroundColor = accent ? self.tintColor : .systemBlue
        self.accessibilityLabel = strings.moreTasksSpoken(count, needsYou: accent)
        self.accessibilityHint = strings.morePillHint
        self.setNeedsLayout()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        return CGSize(width: self.label.sizeThatFits(size).width + 34.0, height: 30.0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.dot.frame = CGRect(x: 12.0, y: (self.bounds.height - 8.0) / 2.0, width: 8.0, height: 8.0)
        self.label.frame = CGRect(x: 24.0, y: 0.0, width: self.bounds.width - 30.0, height: self.bounds.height)
    }
}
