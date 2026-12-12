import Foundation
import UIKit
import RelayBrowserKit

/// The browser's start page (docs/relay-browser-v2.md, 1.7; the gallery's `start-relay-*`): instead of `about:blank`
/// and a keyboard, «Сейчас идёт» (the agent's live tasks and background tabs, with «Открыть»), «Избранное» (letter
/// tiles) and «Недавние» (the person's own recent sites). The browser owns its frame; it follows the light or dark
/// style the browser sets on it (Telegram's theme), with system colours.
public final class RelayStartPageView: UIView {
    public var onOpenTask: ((String) -> Void)?
    public var onOpenTab: ((StartPageModel.BackgroundTab) -> Void)?
    public var onOpenSite: ((String) -> Void)?
    public var onAddFavorite: ((StartPageModel.Site) -> Void)?
    public var onRemoveFavorite: ((StartPageModel.Site) -> Void)?

    private let scrollView = UIScrollView()
    private let liveScroll = UIScrollView()
    private var model = StartPageModel(live: [], background: [], favorites: [], recent: [])
    private var strings = AgentStrings(.en)
    private var sectionViews: [UIView] = []
    private var liveCards: [UIView] = []
    private var tiles: [UIView] = []
    private var recentRows: [UIView] = []
    private let emptyLabel = UILabel()

    static let tileColors: [UIColor] = [
        UIColor(red: 1.0, green: 0.55, blue: 0.0, alpha: 1.0),
        UIColor(red: 0.20, green: 0.78, blue: 0.40, alpha: 1.0),
        UIColor(red: 0.16, green: 0.22, blue: 0.48, alpha: 1.0),
        UIColor(red: 0.48, green: 0.38, blue: 1.0, alpha: 1.0),
        UIColor(red: 0.96, green: 0.26, blue: 0.36, alpha: 1.0),
        UIColor(red: 0.16, green: 0.55, blue: 0.95, alpha: 1.0),
        UIColor(red: 0.20, green: 0.20, blue: 0.24, alpha: 1.0),
    ]

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.accessibilityIdentifier = "relay-browser-start-page"
        self.backgroundColor = .systemBackground
        self.scrollView.alwaysBounceVertical = true
        self.scrollView.keyboardDismissMode = .onDrag
        self.addSubview(self.scrollView)
        self.liveScroll.showsHorizontalScrollIndicator = false
        self.liveScroll.alwaysBounceHorizontal = true
        self.emptyLabel.font = .systemFont(ofSize: 15.0)
        self.emptyLabel.textColor = .secondaryLabel
        self.emptyLabel.numberOfLines = 0
        self.emptyLabel.textAlignment = .center
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func update(model: StartPageModel, strings: AgentStrings) {
        // The page refreshes every few seconds: an unchanged model keeps the views (a tap or a drag in flight).
        guard model != self.model || strings != self.strings || self.sectionViews.isEmpty && !model.isEmpty else {
            return
        }
        self.model = model
        self.strings = strings
        self.accessibilityLanguage = strings.language.rawValue
        self.rebuild()
    }

    public var debugText: String {
        var parts: [String] = []
        for section in self.model.sections {
            switch section {
            case let .live(tasks, background):
                parts.append("live: " + (tasks.map { "\($0.bot) · \($0.title) [\($0.state.rawValue)]" } + background.map { "\($0.app) · \($0.label) [\($0.state.rawValue)]" }).joined(separator: ", "))
            case let .favorites(sites):
                parts.append("favorites: " + sites.map(\.host).joined(separator: ", "))
            case let .recent(sites):
                parts.append("recent: " + sites.map(\.host).joined(separator: ", "))
            }
        }
        return parts.isEmpty ? "empty" : parts.joined(separator: " | ")
    }

    // MARK: Building

    private func rebuild() {
        for view in self.sectionViews + self.liveCards + self.tiles + self.recentRows {
            view.removeFromSuperview()
        }
        self.sectionViews = []
        self.liveCards = []
        self.tiles = []
        self.recentRows = []
        self.menuSites = [:]
        self.emptyLabel.removeFromSuperview()
        self.liveScroll.removeFromSuperview()

        if self.model.isEmpty {
            self.emptyLabel.text = self.strings.startEmpty
            self.scrollView.addSubview(self.emptyLabel)
        }
        for section in self.model.sections {
            switch section {
            case let .live(tasks, background):
                self.sectionViews.append(self.header(self.strings.happeningNow))
                self.scrollView.addSubview(self.liveScroll)
                for task in tasks {
                    self.liveCards.append(self.taskCard(task))
                }
                for tab in background {
                    self.liveCards.append(self.tabCard(tab))
                }
                for card in self.liveCards {
                    self.liveScroll.addSubview(card)
                }
            case let .favorites(sites):
                self.sectionViews.append(self.header(self.strings.favorites))
                for site in sites {
                    self.tiles.append(self.tile(site))
                }
            case let .recent(sites):
                self.sectionViews.append(self.header(self.strings.recent))
                for (index, site) in sites.enumerated() {
                    self.recentRows.append(self.row(site, first: index == 0, last: index == sites.count - 1))
                }
            }
        }
        for view in self.sectionViews + self.tiles + self.recentRows {
            self.scrollView.addSubview(view)
        }
        self.setNeedsLayout()
    }

    private func header(_ text: String) -> UIView {
        let label = UILabel()
        label.text = text.uppercased()
        label.font = .systemFont(ofSize: 13.0, weight: .semibold)
        label.textColor = .secondaryLabel
        label.accessibilityTraits = .header
        return label
    }

    private func taskCard(_ task: StartPageModel.LiveTask) -> UIView {
        let needs = task.state == .needsYou
        let accent = needs ? RelayAgentBrowserBar.attention : RelayAgentBrowserBar.accent
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16.0
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1.5
        card.layer.borderColor = accent.withAlphaComponent(needs ? 1.0 : 0.6).cgColor
        card.accessibilityIdentifier = "relay-start-task-\(task.id)"

        let bot = UILabel()
        bot.text = task.bot
        bot.font = .systemFont(ofSize: 12.0)
        bot.textColor = .secondaryLabel
        let title = UILabel()
        title.text = task.title.isEmpty ? task.site : task.title
        title.font = .systemFont(ofSize: 15.0, weight: .semibold)
        title.textColor = .label
        title.numberOfLines = 2
        let line = UILabel()
        switch task.state {
        case .needsYou:
            line.text = "✋ " + (task.line.isEmpty ? self.strings.needsYou : self.strings.needsYou(task.line))
        case .personHasPage:
            line.text = "✋ " + self.strings.youHaveThePage
        case .working:
            line.text = task.line.isEmpty ? self.strings.workingEllipsis : task.line
        case .waiting:
            line.text = "⏳ " + (task.line.isEmpty ? self.strings.idle : task.line)
        }
        line.font = .systemFont(ofSize: 12.0)
        line.textColor = needs ? RelayAgentBrowserBar.attention : .secondaryLabel
        line.numberOfLines = 2

        var configuration = needs ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.title = needs ? self.strings.open : self.strings.watch
        configuration.baseBackgroundColor = needs ? RelayAgentBrowserBar.attention : nil
        configuration.baseForegroundColor = needs ? .black : .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5.0, leading: 12.0, bottom: 5.0, trailing: 12.0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 14.0, weight: .semibold)
            return attributes
        }
        let button = UIButton(configuration: configuration)
        let id = task.id
        button.addAction(UIAction { [weak self] _ in self?.onOpenTask?(id) }, for: .touchUpInside)
        button.accessibilityIdentifier = "relay-start-task-open-\(task.id)"

        for view in [bot, title, line, button] as [UIView] {
            card.addSubview(view)
        }
        card.tag = 1
        return card
    }

    private func tabCard(_ tab: StartPageModel.BackgroundTab) -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16.0
        card.layer.cornerCurve = .continuous
        card.accessibilityIdentifier = "relay-start-tab-\(tab.id)"
        let app = UILabel()
        app.text = self.strings.backgroundTab
        app.font = .systemFont(ofSize: 12.0)
        app.textColor = .secondaryLabel
        let title = UILabel()
        title.text = (tab.state == .playing ? "▶ " : "") + tab.app
        title.font = .systemFont(ofSize: 15.0, weight: .semibold)
        title.numberOfLines = 2
        let line = UILabel()
        switch tab.state {
        case .playing:
            line.text = self.strings.playing
        case .paused:
            line.text = self.strings.paused
        case .needsYou:
            line.text = self.strings.needsYou
        case .opening, .keeping:
            line.text = tab.label.isEmpty ? tab.site : tab.label
        }
        line.font = .systemFont(ofSize: 12.0)
        line.textColor = tab.state == .needsYou ? RelayAgentBrowserBar.attention : .secondaryLabel
        line.numberOfLines = 2
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.title = self.strings.open
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5.0, leading: 12.0, bottom: 5.0, trailing: 12.0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 14.0, weight: .semibold)
            return attributes
        }
        let button = UIButton(configuration: configuration)
        button.addAction(UIAction { [weak self] _ in self?.onOpenTab?(tab) }, for: .touchUpInside)
        for view in [app, title, line, button] as [UIView] {
            card.addSubview(view)
        }
        card.tag = 1
        return card
    }

    private func letterView(_ site: StartPageModel.Site, size: CGFloat, radius: CGFloat, font: CGFloat) -> UIView {
        let view = UILabel()
        view.text = site.letter
        view.textAlignment = .center
        view.font = .systemFont(ofSize: font, weight: .bold)
        view.textColor = .white
        view.backgroundColor = RelayStartPageView.tileColors[site.colorIndex(count: RelayStartPageView.tileColors.count)]
        view.layer.cornerRadius = radius
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        view.frame = CGRect(x: 0.0, y: 0.0, width: size, height: size)
        return view
    }

    private func tile(_ site: StartPageModel.Site) -> UIView {
        let tile = UIControl()
        tile.accessibilityIdentifier = "relay-start-favorite-\(site.host)"
        tile.isAccessibilityElement = true
        tile.accessibilityLabel = site.shortName
        tile.accessibilityTraits = .link
        let icon = self.letterView(site, size: 56.0, radius: 14.0, font: 22.0)
        icon.isUserInteractionEnabled = false
        tile.addSubview(icon)
        let name = UILabel()
        name.text = site.shortName
        name.font = .systemFont(ofSize: 12.0)
        name.textColor = .label
        name.textAlignment = .center
        name.lineBreakMode = .byTruncatingTail
        tile.addSubview(name)
        let url = site.url
        tile.addAction(UIAction { [weak self] _ in self?.onOpenSite?(url) }, for: .touchUpInside)
        tile.addInteraction(UIContextMenuInteraction(delegate: self))
        tile.tag = 2
        self.menuSites[ObjectIdentifier(tile)] = (site, true)
        return tile
    }

    private func row(_ site: StartPageModel.Site, first: Bool, last: Bool) -> UIView {
        let row = UIControl()
        row.backgroundColor = .secondarySystemBackground
        row.layer.cornerCurve = .continuous
        row.layer.cornerRadius = 14.0
        var corners: CACornerMask = []
        if first {
            corners.formUnion([.layerMinXMinYCorner, .layerMaxXMinYCorner])
        }
        if last {
            corners.formUnion([.layerMinXMaxYCorner, .layerMaxXMaxYCorner])
        }
        row.layer.maskedCorners = corners
        row.accessibilityIdentifier = "relay-start-recent-\(site.host)"
        row.isAccessibilityElement = true
        row.accessibilityLabel = site.title.isEmpty ? site.host : "\(site.title), \(site.host)"
        row.accessibilityTraits = .link
        let icon = self.letterView(site, size: 32.0, radius: 8.0, font: 15.0)
        icon.isUserInteractionEnabled = false
        row.addSubview(icon)
        let title = UILabel()
        title.text = site.title.isEmpty ? site.host : site.title
        title.font = .systemFont(ofSize: 15.0)
        title.textColor = .label
        row.addSubview(title)
        let host = UILabel()
        host.text = site.host
        host.font = .systemFont(ofSize: 12.0)
        host.textColor = .secondaryLabel
        row.addSubview(host)
        if !last {
            let separator = UIView()
            separator.backgroundColor = .separator
            separator.tag = 9
            row.addSubview(separator)
        }
        let url = site.url
        row.addAction(UIAction { [weak self] _ in self?.onOpenSite?(url) }, for: .touchUpInside)
        row.addInteraction(UIContextMenuInteraction(delegate: self))
        row.tag = 3
        self.menuSites[ObjectIdentifier(row)] = (site, false)
        return row
    }

    private var menuSites: [ObjectIdentifier: (site: StartPageModel.Site, favorite: Bool)] = [:]

    // MARK: Layout (the browser sets the frame)

    public override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        self.scrollView.frame = bounds
        let side: CGFloat = 16.0
        let width = min(bounds.width - 2.0 * side, 600.0)
        let x = floor((bounds.width - width) / 2.0)
        var y: CGFloat = 20.0
        if self.model.isEmpty {
            let height = self.emptyLabel.sizeThatFits(CGSize(width: width - 32.0, height: .greatestFiniteMagnitude)).height
            self.emptyLabel.frame = CGRect(x: x + 16.0, y: max(40.0, bounds.height * 0.3), width: width - 32.0, height: height)
        }
        var headers = self.sectionViews.makeIterator()
        for section in self.model.sections {
            guard let header = headers.next() else { break }
            header.frame = CGRect(x: x + 4.0, y: y, width: width - 8.0, height: 18.0)
            y += 26.0
            switch section {
            case .live:
                let cardWidth: CGFloat = 156.0
                let cardHeight: CGFloat = 132.0
                self.liveScroll.frame = CGRect(x: 0.0, y: y, width: bounds.width, height: cardHeight)
                var cx = x
                for card in self.liveCards {
                    card.frame = CGRect(x: cx, y: 0.0, width: cardWidth, height: cardHeight)
                    self.layoutCard(card)
                    cx += cardWidth + 10.0
                }
                self.liveScroll.contentSize = CGSize(width: cx - 10.0 + x, height: cardHeight)
                y += cardHeight + 24.0
            case .favorites:
                let columns: CGFloat = 4.0
                let cell = floor(width / columns)
                for (index, tile) in self.tiles.enumerated() {
                    let column = CGFloat(index % 4)
                    let rowIndex = CGFloat(index / 4)
                    tile.frame = CGRect(x: x + column * cell, y: y + rowIndex * 84.0, width: cell, height: 80.0)
                    if let icon = tile.subviews.first, let name = tile.subviews.last as? UILabel {
                        icon.frame = CGRect(x: floor((cell - 56.0) / 2.0), y: 0.0, width: 56.0, height: 56.0)
                        name.frame = CGRect(x: 2.0, y: 60.0, width: cell - 4.0, height: 16.0)
                    }
                }
                let rows = ceil(CGFloat(self.tiles.count) / columns)
                y += rows * 84.0 + 16.0
            case .recent:
                for row in self.recentRows {
                    row.frame = CGRect(x: x, y: y, width: width, height: 52.0)
                    let labels = row.subviews.compactMap { $0 as? UILabel }
                    if let icon = row.subviews.first {
                        icon.frame = CGRect(x: 12.0, y: 10.0, width: 32.0, height: 32.0)
                    }
                    if labels.count >= 3 {
                        labels[1].frame = CGRect(x: 56.0, y: 8.0, width: width - 68.0, height: 20.0)
                        labels[2].frame = CGRect(x: 56.0, y: 28.0, width: width - 68.0, height: 16.0)
                    }
                    if let separator = row.subviews.first(where: { $0.tag == 9 }) {
                        separator.frame = CGRect(x: 56.0, y: 51.5, width: width - 56.0, height: 0.5)
                    }
                    y += 52.0
                }
                y += 24.0
            }
        }
        self.scrollView.contentSize = CGSize(width: bounds.width, height: y)
    }

    private func layoutCard(_ card: UIView) {
        let width = card.bounds.width
        let labels = card.subviews.compactMap { $0 as? UILabel }
        guard labels.count >= 3, let button = card.subviews.first(where: { $0 is UIButton }) else { return }
        labels[0].frame = CGRect(x: 12.0, y: 10.0, width: width - 24.0, height: 16.0)
        let titleHeight = min(labels[1].sizeThatFits(CGSize(width: width - 24.0, height: 40.0)).height, 40.0)
        labels[1].frame = CGRect(x: 12.0, y: 28.0, width: width - 24.0, height: titleHeight)
        let lineHeight = min(labels[2].sizeThatFits(CGSize(width: width - 24.0, height: 32.0)).height, 32.0)
        labels[2].frame = CGRect(x: 12.0, y: 30.0 + titleHeight, width: width - 24.0, height: lineHeight)
        let size = button.sizeThatFits(CGSize(width: width - 24.0, height: 30.0))
        button.frame = CGRect(x: 12.0, y: card.bounds.height - 12.0 - 30.0, width: min(size.width, width - 24.0), height: 30.0)
    }
}

extension RelayStartPageView: UIContextMenuInteractionDelegate {
    /// Touch and hold a tile: «Убрать из избранного»; a recent site: «В избранное».
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let view = interaction.view, let entry = self.menuSites[ObjectIdentifier(view)] else {
            return nil
        }
        let strings = self.strings
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            if entry.favorite {
                return UIMenu(children: [UIAction(title: strings.removeFromFavorites, image: UIImage(systemName: "star.slash"), attributes: .destructive) { _ in
                    self?.onRemoveFavorite?(entry.site)
                }])
            }
            return UIMenu(children: [UIAction(title: strings.addToFavorites, image: UIImage(systemName: "star")) { _ in
                self?.onAddFavorite?(entry.site)
            }])
        }
    }
}
