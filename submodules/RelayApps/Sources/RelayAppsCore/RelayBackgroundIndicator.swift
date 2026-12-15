import Foundation
import UIKit

/// The person's view of the background tabs (docs/relay-background-tabs.md, "Visibility and control"): a small capsule
/// over Relay whenever a tab lives (bottom centre, above the tab bar and the keyboard; the agent's chip lives on the
/// side edges), with play/pause for an audio tab and ✕ (Stop; with several tabs, Stop all). A tap opens the list: per
/// tab what it does, play/pause, Show Page, Open App, Stop, and Stop All. Touches outside go through.
public final class RelayBackgroundIndicatorOverlay: UIView {
    private let background: RelayAppBackgroundTabs
    private var observer: Int?
    private let capsule = UIControl()
    private let iconLabel = UILabel()
    private let titleLabel = UILabel()
    private let lineLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let dim = UIControl()
    private let list = UIView()
    private let stack = UIStackView()
    private var safeInsets: UIEdgeInsets = .zero
    private var bottomTaken: CGFloat = 0.0
    private var listShown = false

    /// The host shows the overlay while this is true (a tab lives).
    public var onVisibilityChanged: ((Bool) -> Void)?
    /// Show Page: the tab's current address in Relay's browser (the same session).
    public var onShowPage: ((URL) -> Void)?
    /// Open App: the tab's app.
    public var onOpenApp: ((String) -> Void)?
    public private(set) var hasTabs = false

    public init(background: RelayAppBackgroundTabs) {
        self.background = background
        super.init(frame: UIScreen.main.bounds)
        self.backgroundColor = .clear

        self.dim.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        self.dim.alpha = 0.0
        self.dim.isHidden = true
        self.dim.addAction(UIAction { [weak self] _ in self?.setListShown(false) }, for: .touchUpInside)
        self.addSubview(self.dim)

        self.capsule.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.16, alpha: 0.96) : UIColor(white: 1.0, alpha: 0.97) }
        self.capsule.layer.cornerRadius = 22.0
        self.capsule.layer.cornerCurve = .continuous
        self.capsule.layer.shadowColor = UIColor.black.cgColor
        self.capsule.layer.shadowOpacity = 0.18
        self.capsule.layer.shadowRadius = 10.0
        self.capsule.layer.shadowOffset = CGSize(width: 0.0, height: 3.0)
        self.capsule.accessibilityIdentifier = "relay-background-pill"
        self.capsule.isAccessibilityElement = false
        self.capsule.addAction(UIAction { [weak self] _ in self?.setListShown(!(self?.listShown ?? true)) }, for: .touchUpInside)
        self.addSubview(self.capsule)

        self.iconLabel.font = .systemFont(ofSize: 18.0)
        self.iconLabel.textAlignment = .center
        self.iconLabel.layer.cornerRadius = 8.0
        self.iconLabel.layer.masksToBounds = true
        self.iconLabel.isUserInteractionEnabled = false
        self.capsule.addSubview(self.iconLabel)
        self.titleLabel.font = .systemFont(ofSize: 13.0, weight: .semibold)
        self.titleLabel.textColor = .label
        self.titleLabel.isUserInteractionEnabled = false
        self.lineLabel.font = .systemFont(ofSize: 12.0)
        self.lineLabel.textColor = .secondaryLabel
        self.lineLabel.isUserInteractionEnabled = false
        self.capsule.addSubview(self.titleLabel)
        self.capsule.addSubview(self.lineLabel)

        self.playButton.tintColor = .label
        self.playButton.accessibilityIdentifier = "relay-background-play"
        self.playButton.addAction(UIAction { [weak self] _ in self?.togglePlaying() }, for: .touchUpInside)
        self.capsule.addSubview(self.playButton)
        self.stopButton.tintColor = .secondaryLabel
        self.stopButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        self.stopButton.accessibilityIdentifier = "relay-background-stop"
        self.stopButton.addAction(UIAction { [weak self] _ in self?.stopFromCapsule() }, for: .touchUpInside)
        self.capsule.addSubview(self.stopButton)

        self.list.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.14, alpha: 0.98) : UIColor(white: 1.0, alpha: 0.98) }
        self.list.layer.cornerRadius = 18.0
        self.list.layer.cornerCurve = .continuous
        self.list.layer.shadowColor = UIColor.black.cgColor
        self.list.layer.shadowOpacity = 0.2
        self.list.layer.shadowRadius = 14.0
        self.list.isHidden = true
        self.list.accessibilityIdentifier = "relay-background-list"
        self.stack.axis = .vertical
        self.stack.spacing = 0.0
        self.list.addSubview(self.stack)
        self.addSubview(self.list)

        self.observer = background.addObserver { [weak self] in
            self?.refresh()
        }
        self.refresh()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        if let observer = self.observer {
            let background = self.background
            relayOnMain {
                background.removeObserver(observer)
            }
        }
    }

    public func updateGeometry(safeInsets: UIEdgeInsets, bottomTaken: CGFloat) {
        self.safeInsets = safeInsets
        self.bottomTaken = bottomTaken
        self.setNeedsLayout()
    }

    // MARK: Content

    /// One line per tab state: "Playing · Song — Artist", "Paused", "Keeping the session", "Needs you", "Open".
    static func stateLine(_ tab: RelayAppBackgroundTabs.Tab) -> String {
        let media = tab.mediaLine
        let strings = RelayAppsStrings.current
        switch tab.state {
        case "playing":
            return media.isEmpty ? strings.playing : "\(strings.playing) · \(media)"
        case "paused":
            return media.isEmpty ? strings.paused : "\(strings.paused) · \(media)"
        case "needs_person":
            return strings.needsYouOn(tab.host)
        case "loading":
            return strings.opening(tab.host)
        default:
            if tab.keepsAlive {
                return strings.keepingOpen(tab.host)
            }
            return tab.host.isEmpty ? strings.openState : strings.hostOpen(tab.host)
        }
    }

    private func refresh() {
        let tabs = self.background.tabs
        let visible = !tabs.isEmpty
        if visible != self.hasTabs {
            self.hasTabs = visible
            self.onVisibilityChanged?(visible)
        }
        if !visible {
            self.setListShown(false)
            return
        }
        let front = tabs.first(where: { $0.playing }) ?? tabs.first(where: { $0.isAudio }) ?? tabs[0]
        let info = self.background.appInfo(front.appId)
        self.iconLabel.text = info.icon.isEmpty ? "🌐" : info.icon
        self.iconLabel.backgroundColor = RelayBackgroundIndicatorOverlay.color(info.color) ?? .tertiarySystemFill
        if tabs.count == 1 {
            self.titleLabel.text = front.label.isEmpty ? info.name : "\(info.name) · \(front.label)"
            self.lineLabel.text = RelayBackgroundIndicatorOverlay.stateLine(front)
        } else {
            self.titleLabel.text = RelayAppsStrings.current.backgroundTabs(tabs.count)
            self.lineLabel.text = "\(info.name): \(RelayBackgroundIndicatorOverlay.stateLine(front))"
        }
        let audio = front.isAudio
        self.playButton.isHidden = !audio
        self.playButton.setImage(UIImage(systemName: front.playing ? "pause.fill" : "play.fill"), for: .normal)
        self.playButton.accessibilityLabel = front.playing ? RelayAppsStrings.current.pause : RelayAppsStrings.current.play
        self.stopButton.accessibilityLabel = tabs.count == 1 ? RelayAppsStrings.current.stopBackgroundTabSpoken : RelayAppsStrings.current.stopAllBackgroundTabsSpoken
        self.capsule.accessibilityLabel = "\(self.titleLabel.text ?? ""), \(self.lineLabel.text ?? "")"
        if self.listShown {
            self.rebuildList()
        }
        self.setNeedsLayout()
    }

    static func color(_ hex: String) -> UIColor? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        guard text.count == 6, let value = UInt32(text, radix: 16) else {
            return nil
        }
        return UIColor(red: CGFloat((value >> 16) & 0xff) / 255.0, green: CGFloat((value >> 8) & 0xff) / 255.0, blue: CGFloat(value & 0xff) / 255.0, alpha: 1.0)
    }

    private func frontTab() -> RelayAppBackgroundTabs.Tab? {
        let tabs = self.background.tabs
        return tabs.first(where: { $0.playing }) ?? tabs.first(where: { $0.isAudio }) ?? tabs.first
    }

    private func togglePlaying() {
        guard let tab = self.frontTab(), tab.isAudio else {
            return
        }
        Task { @MainActor in
            await self.background.perform("toggle", on: tab)
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.background.pollMedia(tab)
        }
    }

    private func stopFromCapsule() {
        if self.background.tabs.count == 1, let tab = self.background.tabs.first {
            self.background.stop(tab)
        } else {
            self.background.stopAll()
        }
    }

    // MARK: The list

    private func setListShown(_ shown: Bool) {
        guard shown != self.listShown else {
            return
        }
        self.listShown = shown && self.hasTabs
        if self.listShown {
            self.rebuildList()
        }
        self.dim.isHidden = false
        self.list.isHidden = false
        UIView.animate(withDuration: 0.2, animations: {
            self.dim.alpha = self.listShown ? 1.0 : 0.0
            self.list.alpha = self.listShown ? 1.0 : 0.0
        }, completion: { _ in
            self.dim.isHidden = !self.listShown
            self.list.isHidden = !self.listShown
        })
        self.setNeedsLayout()
    }

    private func rebuildList() {
        for view in self.stack.arrangedSubviews {
            self.stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for tab in self.background.tabs {
            self.stack.addArrangedSubview(self.row(tab))
        }
        let footer = UIButton(type: .system)
        footer.setTitle(RelayAppsStrings.current.stopAll, for: .normal)
        footer.setTitleColor(.systemRed, for: .normal)
        footer.titleLabel?.font = .systemFont(ofSize: 15.0, weight: .semibold)
        footer.accessibilityIdentifier = "relay-background-stop-all"
        footer.heightAnchor.constraint(equalToConstant: 44.0).isActive = true
        footer.addAction(UIAction { [weak self] _ in
            self?.background.stopAll()
        }, for: .touchUpInside)
        self.stack.addArrangedSubview(footer)
    }

    private func row(_ tab: RelayAppBackgroundTabs.Tab) -> UIView {
        let info = self.background.appInfo(tab.appId)
        let row = UIView()
        row.heightAnchor.constraint(equalToConstant: 92.0).isActive = true
        let icon = UILabel()
        icon.text = info.icon.isEmpty ? "🌐" : info.icon
        icon.font = .systemFont(ofSize: 20.0)
        icon.textAlignment = .center
        icon.backgroundColor = RelayBackgroundIndicatorOverlay.color(info.color) ?? .tertiarySystemFill
        icon.layer.cornerRadius = 9.0
        icon.layer.masksToBounds = true
        icon.frame = CGRect(x: 14.0, y: 12.0, width: 36.0, height: 36.0)
        row.addSubview(icon)
        let title = UILabel()
        title.font = .systemFont(ofSize: 15.0, weight: .semibold)
        title.text = tab.label.isEmpty ? info.name : "\(info.name) · \(tab.label)"
        let line = UILabel()
        line.font = .systemFont(ofSize: 13.0)
        line.textColor = tab.state == "needs_person" ? .systemOrange : .secondaryLabel
        line.text = RelayBackgroundIndicatorOverlay.stateLine(tab)
        row.addSubview(title)
        row.addSubview(line)
        title.translatesAutoresizingMaskIntoConstraints = false
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 60.0),
            title.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14.0),
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 11.0),
            line.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            line.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2.0)
        ])
        let buttons = UIStackView()
        buttons.axis = .horizontal
        buttons.spacing = 14.0
        buttons.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(buttons)
        NSLayoutConstraint.activate([
            buttons.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 60.0),
            buttons.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8.0),
            buttons.heightAnchor.constraint(equalToConstant: 30.0)
        ])
        func button(_ text: String, _ symbol: String, destructive: Bool = false, id: String, _ action: @escaping () -> Void) -> UIButton {
            let b = UIButton(type: .system)
            b.setTitle(" \(text)", for: .normal)
            b.setImage(UIImage(systemName: symbol), for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14.0, weight: .medium)
            b.tintColor = destructive ? .systemRed : .systemBlue
            b.accessibilityIdentifier = id
            b.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return b
        }
        if tab.isAudio {
            buttons.addArrangedSubview(button(tab.playing ? RelayAppsStrings.current.pause : RelayAppsStrings.current.play, tab.playing ? "pause.fill" : "play.fill", id: "relay-background-row-play") { [weak self, weak tab] in
                guard let self, let tab else { return }
                Task { @MainActor in
                    await self.background.perform("toggle", on: tab)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    self.background.pollMedia(tab)
                }
            })
        }
        buttons.addArrangedSubview(button(RelayAppsStrings.current.showPage, "safari", id: "relay-background-row-show") { [weak self, weak tab] in
            guard let self, let tab, let url = URL(string: tab.url), url.scheme?.hasPrefix("http") == true else { return }
            self.setListShown(false)
            self.onShowPage?(url)
        })
        buttons.addArrangedSubview(button(RelayAppsStrings.current.openAppButton, "app", id: "relay-background-row-open") { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.setListShown(false)
            self.onOpenApp?(tab.appId)
        })
        buttons.addArrangedSubview(button(RelayAppsStrings.current.stop, "stop.circle", destructive: true, id: "relay-background-row-stop") { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.background.stop(tab)
        })
        return row
    }

    // MARK: Layout and touches

    override public func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.dim.frame = bounds
        let width = min(280.0, bounds.width - 32.0)
        let height: CGFloat = 50.0
        // Over the tab bar (iOS 26's floating bar is ~62 pt over the safe area). The overlay's own layout may report no
        // bottom inset (a root overlay), so the window's counts too.
        let safeBottom = max(self.safeInsets.bottom, self.window?.safeAreaInsets.bottom ?? 0.0)
        let bottom = max(self.bottomTaken, safeBottom + 62.0)
        self.capsule.frame = CGRect(x: floor((bounds.width - width) / 2.0), y: bounds.height - bottom - height - 10.0, width: width, height: height)
        self.capsule.layer.cornerRadius = height / 2.0
        self.iconLabel.frame = CGRect(x: 8.0, y: 9.0, width: 32.0, height: 32.0)
        let buttonSize: CGFloat = 36.0
        self.stopButton.frame = CGRect(x: width - buttonSize - 6.0, y: 7.0, width: buttonSize, height: buttonSize)
        self.playButton.frame = CGRect(x: self.stopButton.frame.minX - buttonSize, y: 7.0, width: buttonSize, height: buttonSize)
        let textRight = (self.playButton.isHidden ? self.stopButton.frame.minX : self.playButton.frame.minX) - 4.0
        self.titleLabel.frame = CGRect(x: 48.0, y: 7.0, width: textRight - 48.0, height: 18.0)
        self.lineLabel.frame = CGRect(x: 48.0, y: 25.0, width: textRight - 48.0, height: 17.0)

        let listWidth = min(360.0, bounds.width - 24.0)
        let listHeight = CGFloat(self.background.tabs.count) * 92.0 + 44.0 + 8.0
        self.list.frame = CGRect(x: floor((bounds.width - listWidth) / 2.0), y: self.capsule.frame.minY - listHeight - 10.0, width: listWidth, height: listHeight)
        self.stack.frame = CGRect(x: 0.0, y: 4.0, width: listWidth, height: listHeight - 8.0)
    }

    override public func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard self.hasTabs else {
            return nil
        }
        if self.listShown {
            if let hit = self.list.hitTest(self.convert(point, to: self.list), with: event) {
                return hit
            }
            if let hit = self.capsule.hitTest(self.convert(point, to: self.capsule), with: event) {
                return hit
            }
            return self.dim
        }
        return self.capsule.hitTest(self.convert(point, to: self.capsule), with: event)
    }

    /// DEBUG state: what the capsule says.
    public var debugText: String {
        return "\(self.titleLabel.text ?? "") | \(self.lineLabel.text ?? "")\(self.listShown ? " | list" : "")"
    }
}
