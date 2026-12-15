import Foundation
import UIKit
import RelayAppsCore
import RelayBrowserKit

/// The browser's start page, «Relay-хаб» (docs/relay-browser-v2.md, 1.7 and 3.3; the lab's `start-relay-*`): instead
/// of `about:blank` and a keyboard, «Сейчас идёт» (the agent's live tasks and background tabs), «Избранное» (tiles,
/// «Изменить» to reorder and remove), «Из ваших чатов» (links people sent), «Попросить Виталика» (requests for the
/// person's sites, typed into the bot's chat) and «Приложения». The browser owns its frame; it follows the light or
/// dark style the browser sets on it (Telegram's theme).
public final class RelayStartPageView: UIView {
    public var onOpenTask: ((String) -> Void)?
    public var onOpenTab: ((StartPageModel.BackgroundTab) -> Void)?
    public var onOpenSite: ((String) -> Void)?
    public var onAddFavorite: ((StartPageModel.Site) -> Void)?
    public var onRemoveFavorite: ((StartPageModel.Site) -> Void)?
    /// «Готово» after «Изменить»: the addresses shown, and the same in their new order without the removed ones.
    public var onEditFavorites: (([String], [String]) -> Void)?
    /// «Все · N» beside «Сейчас идёт».
    public var onShowAllLive: (() -> Void)?
    public var onAsk: ((StartAsk.Chip) -> Void)?
    public var onOpenApp: ((String) -> Void)?
    /// Every chat link «Все» lists (newest first).
    public var allChatLinks: (() -> [StartPageModel.ChatLink])?

    private let scrollView = UIScrollView()
    private var model = StartPageModel(live: [], background: [], favorites: [], recent: [])
    private var strings = AgentStrings(.en)
    private var now: Double = 0.0
    /// A model that came while favourites were edited: applied at «Готово».
    private var pending: (StartPageModel, AgentStrings, Double)?
    private var blocks: [Block] = []
    private let emptyLabel = UILabel()

    private enum Content {
        case live(UIScrollView, [UIView])
        case favorites(RelayFavoritesGrid)
        case rows(RelayHubRowsBox)
        case chips(RelayHubChips)
        case apps(UIScrollView, [UIView])
    }

    private struct Block {
        var header: RelayHubHeader
        var content: Content
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.accessibilityIdentifier = "relay-browser-start-page"
        self.backgroundColor = RelayHubPalette.background
        self.scrollView.alwaysBounceVertical = true
        self.scrollView.keyboardDismissMode = .onDrag
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.addSubview(self.scrollView)
        self.emptyLabel.font = RelayTextSize.font(15.0)
        self.emptyLabel.textColor = RelayHubPalette.muted
        self.emptyLabel.numberOfLines = 0
        self.emptyLabel.textAlignment = .center
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public func update(model: StartPageModel, strings: AgentStrings, now: Double = Date().timeIntervalSince1970) {
        if self.isEditingFavorites {
            self.pending = (model, strings, now)
            return
        }
        // The page refreshes every few seconds: an unchanged model keeps the views (a tap or a drag in flight); the
        // times of the chat links move by the minute.
        let minuteChanged = Int(now / 60.0) != Int(self.now / 60.0)
        guard model != self.model || strings != self.strings || minuteChanged || self.blocks.isEmpty && !model.isEmpty else {
            return
        }
        self.model = model
        self.strings = strings
        self.now = now
        self.accessibilityLanguage = strings.language.rawValue
        self.rebuild()
    }

    public var debugText: String {
        let sections = self.model.debugSections(self.strings, now: self.now)
        return sections.isEmpty ? "empty" : sections.map { "\($0.name): " + $0.rows.joined(separator: ", ") }.joined(separator: " | ")
    }

    /// The sections and their rows (the debug remote's `startPageSections`).
    public var debugSections: [[String: Any]] {
        return self.model.debugSections(self.strings, now: self.now).map { ["name": $0.name, "rows": $0.rows] }
    }

    // MARK: Editing favourites

    public var isEditingFavorites: Bool {
        return self.favoritesGrid?.isEditing ?? false
    }

    private var favoritesGrid: RelayFavoritesGrid? {
        for block in self.blocks {
            if case let .favorites(grid) = block.content {
                return grid
            }
        }
        return nil
    }

    private var favoritesHeader: RelayHubHeader? {
        for block in self.blocks {
            if case .favorites = block.content {
                return block.header
            }
        }
        return nil
    }

    /// «Изменить»: the tiles shake, a tile's ⊖ removes it, a drag moves it.
    @discardableResult
    public func beginEditingFavorites() -> Bool {
        guard let grid = self.favoritesGrid, !grid.isEditing else {
            return false
        }
        grid.setEditing(true)
        self.favoritesHeader?.setAction(self.strings.done)
        return true
    }

    /// «Готово»: the new order is saved (`onEditFavorites`), and a model that came meanwhile is shown.
    @discardableResult
    public func endEditingFavorites() -> Bool {
        guard let grid = self.favoritesGrid, grid.isEditing else {
            return false
        }
        grid.setEditing(false)
        self.favoritesHeader?.setAction(self.strings.edit)
        let shown = grid.originalURLs
        let edited = grid.sites.map(\.url)
        if shown != edited {
            self.onEditFavorites?(shown, edited)
        }
        if let (model, strings, now) = self.pending {
            self.pending = nil
            self.update(model: model, strings: strings, now: now)
        }
        return true
    }

    /// The edit's moves for tests and the debug remote (a drag does the same).
    @discardableResult
    public func moveFavorite(from: Int, to: Int) -> Bool {
        guard let grid = self.favoritesGrid, grid.isEditing else {
            return false
        }
        return grid.move(from: from, to: to)
    }

    @discardableResult
    public func removeFavorite(host: String) -> Bool {
        guard let grid = self.favoritesGrid, grid.isEditing, let index = grid.sites.firstIndex(where: { $0.host == host }) else {
            return false
        }
        grid.remove(at: index)
        return true
    }

    public var editingFavoriteHosts: [String] {
        return self.favoritesGrid?.sites.map(\.host) ?? []
    }

    // MARK: Building

    /// The style the views were built in: borders and rings hold resolved colours, and the browser sets the style
    /// (Telegram's theme) after the first build.
    private var builtStyle: UIUserInterfaceStyle?

    private func rebuild() {
        self.builtStyle = self.traitCollection.userInterfaceStyle
        for block in self.blocks {
            block.header.removeFromSuperview()
            switch block.content {
            case let .live(view, _), let .apps(view, _):
                view.removeFromSuperview()
            case let .favorites(view):
                view.removeFromSuperview()
            case let .rows(view):
                view.removeFromSuperview()
            case let .chips(view):
                view.removeFromSuperview()
            }
        }
        self.blocks = []
        self.menuSites = [:]
        self.menuChatLinks = [:]
        self.menuApps = [:]
        self.menuTriggers = []
        self.emptyLabel.removeFromSuperview()

        if self.model.isEmpty {
            self.emptyLabel.text = self.strings.startEmpty
            self.scrollView.addSubview(self.emptyLabel)
        }
        let strings = self.strings
        for section in self.model.sections {
            switch section {
            case let .live(tasks, background):
                let header = RelayHubHeader(title: strings.happeningNow, action: strings.allCount(self.model.liveCount), identifier: "relay-start-live-all")
                header.onAction = { [weak self] in self?.onShowAllLive?() }
                let strip = UIScrollView()
                strip.showsHorizontalScrollIndicator = false
                strip.alwaysBounceHorizontal = true
                strip.clipsToBounds = false
                let cards = tasks.map { self.taskCard($0) } + background.map { self.tabCard($0) }
                for card in cards {
                    strip.addSubview(card)
                }
                self.blocks.append(Block(header: header, content: .live(strip, cards)))
            case let .favorites(sites):
                let header = RelayHubHeader(title: strings.favorites, action: strings.edit, identifier: "relay-start-favorites-edit")
                let grid = RelayFavoritesGrid(sites: sites, strings: strings)
                grid.onOpen = { [weak self] url in self?.onOpenSite?(url) }
                header.onAction = { [weak self] in
                    guard let self else { return }
                    if self.isEditingFavorites {
                        self.endEditingFavorites()
                    } else {
                        self.beginEditingFavorites()
                    }
                }
                for tile in grid.tiles {
                    self.addMenu(to: tile)
                    if let site = grid.site(of: tile) {
                        self.menuSites[ObjectIdentifier(tile)] = (site, true)
                    }
                }
                self.blocks.append(Block(header: header, content: .favorites(grid)))
            case let .recent(sites):
                let header = RelayHubHeader(title: strings.recent, action: nil, identifier: "relay-start-recent")
                let rows = sites.map { site -> RelayHubRow in
                    let row = RelayHubRow(
                        icon: RelayHubBadgeView(badge: SiteBadge.of(site), size: 34.0, radius: 9.0, font: 15.0),
                        title: NSAttributedString(string: site.title.isEmpty ? site.host : site.title, attributes: [.font: RelayTextSize.font(15.0, weight: .medium), .foregroundColor: RelayHubPalette.text]),
                        detail: NSAttributedString(string: site.host, attributes: [.font: RelayTextSize.font(13.0), .foregroundColor: RelayHubPalette.muted]),
                        trailing: nil,
                        identifier: "relay-start-recent-\(site.host)"
                    )
                    let url = site.url
                    row.addAction(UIAction { [weak self] _ in self?.onOpenSite?(url) }, for: .touchUpInside)
                    self.addMenu(to: row)
                    self.menuSites[ObjectIdentifier(row)] = (site, false)
                    return row
                }
                self.blocks.append(Block(header: header, content: .rows(RelayHubRowsBox(rows: rows))))
            case let .chatLinks(links, _):
                let header = RelayHubHeader(title: strings.fromYourChats, action: strings.all, identifier: "relay-start-chats-all")
                header.onAction = { [weak self] in self?.showAllChatLinks() }
                let rows = links.enumerated().map { index, link -> RelayHubRow in
                    let row = self.chatRow(link, index: index, query: "", now: self.now)
                    // Touch and hold: Telegram's menu, nothing opens until a choice (pipeline BROW-052).
                    self.menuChatLinks[ObjectIdentifier(row)] = link
                    self.addMenu(to: row)
                    return row
                }
                self.blocks.append(Block(header: header, content: .rows(RelayHubRowsBox(rows: rows))))
            case let .ask(bot, chips):
                let header = RelayHubHeader(title: strings.askBot(bot), action: nil, identifier: "relay-start-ask")
                let view = RelayHubChips(labels: chips.map { strings.askChipLabel($0, withSite: true) }, bold: false, identifiers: chips.map { "relay-start-ask-\($0.site)-\($0.action.rawValue)" }) { [weak self] index in
                    self?.onAsk?(chips[index])
                }
                self.blocks.append(Block(header: header, content: .chips(view)))
            case let .apps(apps):
                let header = RelayHubHeader(title: strings.apps, action: nil, identifier: "relay-start-apps")
                let strip = UIScrollView()
                strip.showsHorizontalScrollIndicator = false
                strip.alwaysBounceHorizontal = true
                strip.clipsToBounds = false
                let tiles = apps.map { app -> UIView in
                    let tile = RelayHubTile(icon: RelayHubBadgeView(glyph: app.glyph, color: app.color, size: 52.0, radius: 14.0, font: 24.0), name: app.name, iconSize: 52.0, identifier: "relay-start-app-\(app.id)")
                    let id = app.id
                    tile.addAction(UIAction { [weak self] _ in self?.onOpenApp?(id) }, for: .touchUpInside)
                    self.menuApps[ObjectIdentifier(tile)] = id
                    self.addMenu(to: tile)
                    strip.addSubview(tile)
                    return tile
                }
                self.blocks.append(Block(header: header, content: .apps(strip, tiles)))
            }
        }
        for block in self.blocks {
            self.scrollView.addSubview(block.header)
            switch block.content {
            case let .live(view, _), let .apps(view, _):
                self.scrollView.addSubview(view)
            case let .favorites(view):
                self.scrollView.addSubview(view)
            case let .rows(view):
                self.scrollView.addSubview(view)
            case let .chips(view):
                self.scrollView.addSubview(view)
            }
        }
        self.setNeedsLayout()
    }

    func chatRow(_ link: StartPageModel.ChatLink, index: Int, query: String, now: Double?) -> RelayHubRow {
        return RelayStartPageView.chatRow(link, index: index, query: query, now: now, strings: self.strings) { [weak self] url in
            self?.onOpenSite?(url)
        }
    }

    static func chatRow(_ link: StartPageModel.ChatLink, index: Int, query: String, now: Double?, strings: AgentStrings, open: @escaping (String) -> Void) -> RelayHubRow {
        let title = RelayHubRow.highlighted(link.title, query: "", font: RelayTextSize.font(15.0, weight: .medium), color: RelayHubPalette.text, highlight: RelayHubPalette.link)
        let detail = RelayHubRow.highlighted(strings.chatLinkDetail(link, now: now), query: query, font: RelayTextSize.font(13.0), color: RelayHubPalette.muted, highlight: RelayHubPalette.link, highlightFont: RelayTextSize.font(13.0, weight: .semibold))
        let row = RelayHubRow(icon: RelayHubBadgeView(badge: SiteBadge.of(url: link.url), size: 34.0, radius: 9.0, font: 15.0), title: title, detail: detail, trailing: nil, identifier: "relay-start-chat-\(index)")
        let url = link.url
        row.addAction(UIAction { _ in open(url) }, for: .touchUpInside)
        return row
    }

    /// A chip, as a tap on it (the debug remote).
    @discardableResult
    public func performAsk(index: Int) -> Bool {
        for section in self.model.sections {
            if case let .ask(_, chips) = section, chips.indices.contains(index) {
                self.onAsk?(chips[index])
                return true
            }
        }
        return false
    }

    /// «Все» under «Из ваших чатов» as the app's own screen: Relay's adapter presents Telegram's list
    /// (ItemListController, Telegram's modal presentation and «Done»; pipeline BROW-049) and returns how to close it and
    /// whether it is still shown. Unset (the Relay Lab, which has no Telegram), a plain UIKit list stands in.
    public var presentAllChatLinks: ((_ links: [StartPageModel.ChatLink], _ open: @escaping (String) -> Void) -> (dismiss: () -> Void, isShown: () -> Bool))?
    private var presentedChatLinks: (dismiss: () -> Void, isShown: () -> Bool)?

    /// «Все» under «Из ваших чатов».
    public func showAllChatLinks() {
        let links = self.allChatLinks?() ?? []
        let open: (String) -> Void = { [weak self] url in
            self?.onOpenSite?(url)
        }
        if let present = self.presentAllChatLinks {
            self.presentedChatLinks = present(links, open)
            return
        }
        let list = RelayChatLinksController(links: links, strings: self.strings, now: Date().timeIntervalSince1970)
        list.onOpen = open
        let navigation = UINavigationController(rootViewController: list)
        navigation.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle
        var top = self.window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        top?.present(navigation, animated: true)
        self.chatLinksSheet = navigation
    }

    private weak var chatLinksSheet: UIViewController?

    /// Closes «Все»'s list (the debug remote).
    @discardableResult
    public func dismissAllChatLinks() -> Bool {
        if let presented = self.presentedChatLinks, presented.isShown() {
            presented.dismiss()
            self.presentedChatLinks = nil
            return true
        }
        guard let sheet = self.chatLinksSheet, sheet.presentingViewController != nil else {
            return false
        }
        sheet.dismiss(animated: true)
        return true
    }

    public var chatLinksSheetShown: Bool {
        if let presented = self.presentedChatLinks, presented.isShown() {
            return true
        }
        return self.chatLinksSheet?.presentingViewController != nil
    }

    /// A site's badge (its letter on its colour) as an image, for a list row's icon outside this view (BROW-049).
    public static func siteBadgeImage(url: String, size: CGFloat) -> UIImage {
        let radius = floor(size * 0.26)
        let badge = RelayHubBadgeView(badge: SiteBadge.of(url: url), size: size, radius: radius, font: floor(size * 0.45))
        badge.frame = CGRect(x: 0.0, y: 0.0, width: size, height: size)
        badge.layoutIfNeeded()
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { context in
            UIBezierPath(roundedRect: CGRect(x: 0.0, y: 0.0, width: size, height: size), cornerRadius: radius).addClip()
            badge.layer.render(in: context.cgContext)
        }
    }

    private func avatar(_ name: String, state: StartPageModel.LiveTask.State?) -> UIView {
        let container = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 26.0, height: 26.0))
        container.isUserInteractionEnabled = false
        // The gradient under the letter (a sublayer of the label would cover its text).
        let circle = UIView(frame: CGRect(x: 3.0, y: 3.0, width: 20.0, height: 20.0))
        circle.layer.cornerRadius = 10.0
        circle.clipsToBounds = true
        let gradient = CAGradientLayer()
        gradient.colors = [UIColor(rgb: 0x9D7BFF).cgColor, UIColor(rgb: 0x5B8CFF).cgColor]
        gradient.startPoint = CGPoint(x: 0.0, y: 0.0)
        gradient.endPoint = CGPoint(x: 1.0, y: 1.0)
        gradient.frame = circle.bounds
        circle.layer.addSublayer(gradient)
        let letter = UILabel(frame: circle.bounds)
        letter.text = name.first.map { String($0).uppercased() } ?? "•"
        letter.textAlignment = .center
        letter.font = .systemFont(ofSize: 10.0, weight: .bold)
        letter.textColor = .white
        circle.addSubview(letter)
        container.addSubview(circle)
        if let state {
            // The ring: orange while it needs the person, the agent's arc while it works or waits.
            let ring = CAShapeLayer()
            let needs = state == .needsYou
            ring.path = UIBezierPath(arcCenter: CGPoint(x: 13.0, y: 13.0), radius: 12.0, startAngle: needs ? 0.0 : -.pi / 2.0, endAngle: needs ? 2.0 * .pi : .pi, clockwise: true).cgPath
            ring.fillColor = UIColor.clear.cgColor
            ring.strokeColor = (needs ? RelayHubPalette.need : RelayHubPalette.agent).resolvedColor(with: self.traitCollection).withAlphaComponent(needs ? 0.55 : 1.0).cgColor
            ring.lineWidth = 2.0
            ring.lineCap = .round
            container.layer.addSublayer(ring)
            if state == .working {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0.0
                spin.toValue = 2.0 * Double.pi
                spin.duration = 1.1
                spin.repeatCount = .infinity
                ring.frame = container.bounds
                ring.path = UIBezierPath(arcCenter: CGPoint(x: 13.0, y: 13.0), radius: 12.0, startAngle: -.pi / 2.0, endAngle: .pi, clockwise: true).cgPath
                ring.add(spin, forKey: "spin")
            }
        }
        return container
    }

    private func cardButton(_ title: String, needs: Bool, identifier: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.title = title
        configuration.baseBackgroundColor = needs ? RelayHubPalette.need : RelayHubPalette.button
        configuration.baseForegroundColor = needs ? .black : RelayHubPalette.text
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5.0, leading: 12.0, bottom: 5.0, trailing: 12.0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 14.0, weight: .semibold)
            return attributes
        }
        let button = UIButton(configuration: configuration)
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func card(needs: Bool, agent: Bool, identifier: String) -> RelayHubCard {
        let card = RelayHubCard()
        card.backgroundColor = RelayHubPalette.card
        card.layer.cornerRadius = 18.0
        card.layer.cornerCurve = .continuous
        card.accessibilityIdentifier = identifier
        if needs {
            card.tint.backgroundColor = RelayHubPalette.needTint
            card.layer.borderWidth = 2.0
            card.layer.borderColor = RelayHubPalette.need.resolvedColor(with: self.traitCollection).cgColor
        } else if agent {
            card.layer.borderWidth = 1.5
            card.layer.borderColor = RelayHubPalette.agent.resolvedColor(with: self.traitCollection).cgColor
        }
        return card
    }

    private func taskCard(_ task: StartPageModel.LiveTask) -> UIView {
        let needs = task.state == .needsYou
        let card = self.card(needs: needs, agent: true, identifier: "relay-start-task-\(task.id)")
        card.head = self.avatar(task.bot, state: task.state)
        card.name.text = task.bot
        card.title.text = task.title.isEmpty ? task.site : task.title
        switch task.state {
        case .needsYou:
            card.line.text = "✋ " + (task.line.isEmpty ? self.strings.needsYou : self.strings.needsYou(task.line))
        case .personHasPage:
            card.line.text = "✋ " + self.strings.youHaveThePage
        case .working:
            card.line.text = task.line.isEmpty ? self.strings.workingEllipsis : task.line
        case .waiting:
            card.line.text = "⏳ " + (task.line.isEmpty ? self.strings.idle : task.line)
        }
        card.line.textColor = needs ? RelayHubPalette.need : RelayHubPalette.muted
        let id = task.id
        card.button = self.cardButton(needs ? self.strings.open : self.strings.watch, needs: needs, identifier: "relay-start-task-open-\(task.id)") { [weak self] in
            self?.onOpenTask?(id)
        }
        card.assemble()
        return card
    }

    private func tabCard(_ tab: StartPageModel.BackgroundTab) -> UIView {
        let needs = tab.state == .needsYou
        let card = self.card(needs: needs, agent: false, identifier: "relay-start-tab-\(tab.id)")
        card.head = RelayHubBadgeView(badge: SiteBadge.of(url: "https://" + tab.site), size: 16.0, radius: 4.0, font: 10.0)
        card.name.text = self.strings.background
        card.title.text = tab.app
        switch tab.state {
        case .playing:
            card.line.text = "▶ " + self.strings.playing + (tab.label.isEmpty ? "" : " · \(tab.label)")
        case .paused:
            card.line.text = "❚❚ " + self.strings.paused + (tab.label.isEmpty ? "" : " · \(tab.label)")
        case .needsYou:
            card.line.text = "✋ " + self.strings.needsYou
        case .opening, .keeping:
            card.line.text = tab.label.isEmpty ? tab.site : tab.label
        }
        card.line.textColor = needs ? RelayHubPalette.need : RelayHubPalette.muted
        card.button = self.cardButton(self.strings.open, needs: needs, identifier: "relay-start-tab-open-\(tab.id)") { [weak self] in
            self?.onOpenTab?(tab)
        }
        card.assemble()
        return card
    }

    private var menuSites: [ObjectIdentifier: (site: StartPageModel.Site, favorite: Bool)] = [:]
    private var menuChatLinks: [ObjectIdentifier: StartPageModel.ChatLink] = [:]
    private var menuApps: [ObjectIdentifier: String] = [:]
    private var menuTriggers: [RelayMenuTrigger] = []

    // MARK: Layout (the browser sets the frame)

    static let cardSize = CGSize(width: 176.0, height: 134.0)

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let builtStyle = self.builtStyle, builtStyle != self.traitCollection.userInterfaceStyle, !self.isEditingFavorites {
            self.rebuild()
        }
        let bounds = self.bounds
        self.scrollView.frame = bounds
        let side: CGFloat = 16.0
        let width = min(bounds.width - 2.0 * side, 600.0)
        let x = floor((bounds.width - width) / 2.0)
        // The lab's hub starts low, under the reach of a thumb's first glance (`.sp` padding).
        var y: CGFloat = 72.0
        if self.model.isEmpty {
            let height = self.emptyLabel.sizeThatFits(CGSize(width: width - 32.0, height: .greatestFiniteMagnitude)).height
            self.emptyLabel.frame = CGRect(x: x + 16.0, y: max(40.0, bounds.height * 0.3), width: width - 32.0, height: height)
        }
        for block in self.blocks {
            block.header.frame = CGRect(x: x + 2.0, y: y, width: width - 4.0, height: RelayHubHeader.height)
            y += RelayHubHeader.height + 9.0
            switch block.content {
            case let .live(strip, cards):
                let size = RelayStartPageView.cardSize
                strip.frame = CGRect(x: 0.0, y: y, width: bounds.width, height: size.height)
                var cx = x
                for card in cards {
                    card.frame = CGRect(x: cx, y: 0.0, width: size.width, height: size.height)
                    cx += size.width + 10.0
                }
                strip.contentSize = CGSize(width: cx - 10.0 + x, height: size.height)
                y += size.height
            case let .favorites(grid):
                let height = grid.height(width: width)
                grid.frame = CGRect(x: x, y: y, width: width, height: height)
                y += height
            case let .rows(box):
                box.frame = CGRect(x: x, y: y, width: width, height: box.height)
                y += box.height
            case let .chips(chips):
                let height = chips.height(width: width)
                chips.frame = CGRect(x: x, y: y, width: width, height: height)
                y += height
            case let .apps(strip, tiles):
                let item = CGSize(width: 66.0, height: 74.0)
                strip.frame = CGRect(x: 0.0, y: y, width: bounds.width, height: item.height)
                var cx = x
                for tile in tiles {
                    tile.frame = CGRect(origin: CGPoint(x: cx, y: 0.0), size: item)
                    cx += item.width + 8.0
                }
                strip.contentSize = CGSize(width: cx - 8.0 + x, height: item.height)
                y += item.height
            }
            y += 24.0
        }
        self.scrollView.contentSize = CGSize(width: bounds.width, height: y + 80.0)
    }
}

extension RelayStartPageView {
    /// Touch and hold a tile or a recent site: Telegram's context menu, the item lifted (RelayMenus, as the Hub and the
    /// Apps tab: the owner's Telegram parity standard, QA B21); UIKit's in the Relay Lab.
    func addMenu(to view: UIView) {
        self.menuTriggers.append(RelayMenuTrigger(view: view, menu: { [weak self, weak view] in
            guard let self, let view else { return nil }
            return self.menu(for: view)
        }))
    }

    /// A tile: «Изменить», «Убрать из избранного»; a recent site: «В избранное». None while editing.
    func menu(for view: UIView) -> UIMenu? {
        guard !self.isEditingFavorites else {
            return nil
        }
        let strings = self.strings
        if let link = self.menuChatLinks[ObjectIdentifier(view)] {
            // A link from the chats: open it, or copy it (BROW-052; a hold opened it).
            let url = link.url
            return UIMenu(children: [
                RelayMenus.action(title: strings.open, image: UIImage(systemName: "safari")) { [weak self] in
                    self?.onOpenSite?(url)
                },
                RelayMenus.action(title: strings.copyLink, image: UIImage(systemName: "doc.on.doc")) {
                    UIPasteboard.general.string = url
                },
            ])
        }
        if let appId = self.menuApps[ObjectIdentifier(view)] {
            // An app: open it (BROW-052; a hold opened it).
            return UIMenu(children: [
                RelayMenus.action(title: strings.open, image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] in
                    self?.onOpenApp?(appId)
                },
            ])
        }
        guard let entry = self.menuSites[ObjectIdentifier(view)] else {
            return nil
        }
        if entry.favorite {
            return UIMenu(children: [
                RelayMenus.action(title: strings.edit, image: UIImage(systemName: "arrow.up.arrow.down")) { [weak self] in
                    self?.beginEditingFavorites()
                },
                RelayMenus.action(title: strings.removeFromFavorites, image: UIImage(systemName: "star.slash"), attributes: .destructive) { [weak self] in
                    self?.onRemoveFavorite?(entry.site)
                },
            ])
        }
        return UIMenu(children: [RelayMenus.action(title: strings.addToFavorites, image: UIImage(systemName: "star")) { [weak self] in
            self?.onAddFavorite?(entry.site)
        }])
    }
}

/// A live card: who, what, its state, one button.
final class RelayHubCard: UIView {
    let tint = UIView()
    var head: UIView?
    let name = UILabel()
    let title = UILabel()
    let line = UILabel()
    var button: UIButton?

    func assemble() {
        self.clipsToBounds = true
        self.tint.isUserInteractionEnabled = false
        self.addSubview(self.tint)
        if let head {
            self.addSubview(head)
        }
        self.name.font = .systemFont(ofSize: 12.5)
        self.name.textColor = RelayHubPalette.muted
        self.title.font = .systemFont(ofSize: 14.5, weight: .bold)
        self.title.adjustsFontSizeToFitWidth = true
        self.title.minimumScaleFactor = 0.85
        self.title.textColor = RelayHubPalette.text
        self.title.lineBreakMode = .byTruncatingTail
        self.line.font = .systemFont(ofSize: 13.0)
        self.line.numberOfLines = 2
        for view in [self.name, self.title, self.line] {
            self.addSubview(view)
        }
        if let button {
            self.addSubview(button)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.bounds.width
        // The needs-you tint fades down the card (the lab's gradient).
        self.tint.frame = CGRect(x: 0.0, y: 0.0, width: width, height: self.bounds.height * 0.6)
        if self.tint.layer.mask == nil {
            let fade = CAGradientLayer()
            fade.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
            self.tint.layer.mask = fade
        }
        self.tint.layer.mask?.frame = self.tint.bounds
        var nameX: CGFloat = 12.0
        if let head {
            let size = head.bounds.size
            head.frame = CGRect(x: size.width > 20.0 ? 8.0 : 12.0, y: 10.0 + floor((22.0 - size.height) / 2.0), width: size.width, height: size.height)
            nameX = head.frame.maxX + 6.0
        }
        self.name.frame = CGRect(x: nameX, y: 10.0, width: width - nameX - 10.0, height: 22.0)
        self.title.frame = CGRect(x: 11.0, y: 38.0, width: width - 20.0, height: 19.0)
        let lineHeight = min(self.line.sizeThatFits(CGSize(width: width - 20.0, height: 34.0)).height, 34.0)
        self.line.frame = CGRect(x: 11.0, y: 62.0, width: width - 20.0, height: lineHeight)
        if let button {
            let size = button.sizeThatFits(CGSize(width: width - 24.0, height: 30.0))
            button.frame = CGRect(x: 12.0, y: self.bounds.height - 12.0 - 30.0, width: min(size.width, width - 24.0), height: 30.0)
        }
    }
}

/// An icon with its name under it (a favourite, an app).
final class RelayHubTile: UIControl {
    let icon: UIView
    let name = UILabel()
    let iconSize: CGFloat

    init(icon: UIView, name: String, iconSize: CGFloat, identifier: String) {
        self.icon = icon
        self.iconSize = iconSize
        super.init(frame: .zero)
        self.accessibilityIdentifier = identifier
        self.isAccessibilityElement = true
        self.accessibilityLabel = name
        self.accessibilityTraits = .button
        icon.isUserInteractionEnabled = false
        self.addSubview(icon)
        self.name.text = name
        self.name.font = .systemFont(ofSize: 12.0)
        self.name.textColor = RelayHubPalette.text
        self.name.textAlignment = .center
        self.name.lineBreakMode = .byTruncatingTail
        self.addSubview(self.name)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override var isHighlighted: Bool {
        didSet {
            self.icon.alpha = self.isHighlighted ? 0.6 : 1.0
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.bounds.width
        self.icon.frame = CGRect(x: floor((width - self.iconSize) / 2.0), y: 0.0, width: self.iconSize, height: self.iconSize)
        self.name.frame = CGRect(x: 0.0, y: self.iconSize + 6.0, width: width, height: 16.0)
    }
}

/// «Избранное»: four tiles a row. «Изменить» makes them shake: ⊖ removes a tile, a drag moves it.
final class RelayFavoritesGrid: UIView {
    private(set) var sites: [StartPageModel.Site]
    let originalURLs: [String]
    private(set) var tiles: [RelayHubTile] = []
    private var removeButtons: [ObjectIdentifier: UIButton] = [:]
    private let strings: AgentStrings
    private(set) var isEditing = false
    var onOpen: ((String) -> Void)?
    private var dragged: RelayHubTile?
    private var dragGestures: [UILongPressGestureRecognizer] = []
    private var dragOffset: CGPoint = .zero

    static let iconSize: CGFloat = 60.0
    static let rowHeight: CGFloat = 94.0

    init(sites: [StartPageModel.Site], strings: AgentStrings) {
        self.sites = sites
        self.originalURLs = sites.map(\.url)
        self.strings = strings
        super.init(frame: .zero)
        for site in sites {
            let tile = RelayHubTile(icon: RelayHubBadgeView(badge: SiteBadge.of(site), size: RelayFavoritesGrid.iconSize, radius: 16.0, font: 26.0), name: site.shortName, iconSize: RelayFavoritesGrid.iconSize, identifier: "relay-start-favorite-\(site.host)")
            let url = site.url
            tile.addAction(UIAction { [weak self, weak tile] _ in
                guard let self, !self.isEditing else {
                    if let self, let tile {
                        self.wiggle(tile)
                    }
                    return
                }
                self.onOpen?(url)
            }, for: .touchUpInside)
            let remove = UIButton(type: .custom)
            remove.setImage(UIImage(systemName: "minus.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22.0, weight: .semibold)), for: .normal)
            remove.tintColor = UIColor(white: 0.55, alpha: 1.0)
            remove.backgroundColor = .white
            remove.layer.cornerRadius = 11.0
            remove.accessibilityLabel = strings.remove + " " + site.shortName
            remove.accessibilityIdentifier = "relay-start-favorite-remove-\(site.host)"
            remove.isHidden = true
            // VoiceOver offers «Убрать …» only while editing (QA B20: AXe listed them on a start page at rest).
            remove.isAccessibilityElement = false
            remove.addAction(UIAction { [weak self, weak tile] _ in
                guard let self, let tile, let index = self.tiles.firstIndex(where: { $0 === tile }) else { return }
                self.remove(at: index)
            }, for: .touchUpInside)
            tile.addSubview(remove)
            self.removeButtons[ObjectIdentifier(tile)] = remove
            let press = UILongPressGestureRecognizer(target: self, action: #selector(self.dragGesture(_:)))
            press.minimumPressDuration = 0.25
            // Only while editing: else the long press is the tile's context menu.
            press.isEnabled = false
            tile.addGestureRecognizer(press)
            self.dragGestures.append(press)
            self.tiles.append(tile)
            self.addSubview(tile)
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func site(of tile: UIView) -> StartPageModel.Site? {
        guard let index = self.tiles.firstIndex(where: { $0 === tile }), index < self.sites.count else {
            return nil
        }
        return self.sites[index]
    }

    func height(width: CGFloat) -> CGFloat {
        let rows = ceil(CGFloat(max(1, self.tiles.count)) / 4.0)
        return rows * RelayFavoritesGrid.rowHeight - 14.0
    }

    func setEditing(_ editing: Bool) {
        self.isEditing = editing
        for gesture in self.dragGestures {
            gesture.isEnabled = editing
        }
        for tile in self.tiles {
            self.removeButtons[ObjectIdentifier(tile)]?.isHidden = !editing
            self.removeButtons[ObjectIdentifier(tile)]?.isAccessibilityElement = editing
            tile.accessibilityTraits = editing ? [] : .button
            if editing {
                self.wiggle(tile)
            } else {
                tile.layer.removeAnimation(forKey: "wiggle")
            }
        }
    }

    private func wiggle(_ tile: UIView) {
        guard self.isEditing, tile.layer.animation(forKey: "wiggle") == nil else { return }
        let animation = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        animation.values = [-0.03, 0.03, -0.03]
        animation.duration = 0.26
        animation.repeatCount = .infinity
        animation.timeOffset = Double.random(in: 0.0 ..< 0.26)
        tile.layer.add(animation, forKey: "wiggle")
    }

    @discardableResult
    func move(from: Int, to: Int) -> Bool {
        guard from != to, self.sites.indices.contains(from), self.sites.indices.contains(to) else {
            return false
        }
        let site = self.sites.remove(at: from)
        self.sites.insert(site, at: to)
        let tile = self.tiles.remove(at: from)
        self.tiles.insert(tile, at: to)
        UIView.animate(withDuration: 0.25) {
            self.layoutTiles(except: self.dragged)
        }
        return true
    }

    func remove(at index: Int) {
        guard self.sites.indices.contains(index) else { return }
        self.sites.remove(at: index)
        let tile = self.tiles.remove(at: index)
        UIView.animate(withDuration: 0.2, animations: {
            tile.alpha = 0.0
            tile.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
            self.layoutTiles(except: nil)
        }, completion: { _ in
            tile.removeFromSuperview()
        })
    }

    private func cellFrame(_ index: Int) -> CGRect {
        let cell = floor(self.bounds.width / 4.0)
        return CGRect(x: CGFloat(index % 4) * cell, y: CGFloat(index / 4) * RelayFavoritesGrid.rowHeight, width: cell, height: RelayFavoritesGrid.rowHeight - 14.0)
    }

    private func layoutTiles(except skipped: UIView?) {
        for (index, tile) in self.tiles.enumerated() where tile !== skipped {
            tile.bounds = CGRect(origin: .zero, size: self.cellFrame(index).size)
            tile.center = CGPoint(x: self.cellFrame(index).midX, y: self.cellFrame(index).midY)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.layoutTiles(except: self.dragged)
        for tile in self.tiles {
            let x = floor((tile.bounds.width - RelayFavoritesGrid.iconSize) / 2.0)
            self.removeButtons[ObjectIdentifier(tile)]?.frame = CGRect(x: x - 8.0, y: -8.0, width: 22.0, height: 22.0)
        }
    }

    @objc private func dragGesture(_ gesture: UILongPressGestureRecognizer) {
        guard let tile = gesture.view as? RelayHubTile else { return }
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            if !self.isEditing {
                // A long press outside edit mode is the context menu's.
                return
            }
            self.dragged = tile
            self.dragOffset = CGPoint(x: point.x - tile.center.x, y: point.y - tile.center.y)
            self.bringSubviewToFront(tile)
            UIView.animate(withDuration: 0.15) {
                tile.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
            }
        case .changed:
            guard self.dragged === tile else { return }
            tile.center = CGPoint(x: point.x - self.dragOffset.x, y: point.y - self.dragOffset.y)
            if let from = self.tiles.firstIndex(where: { $0 === tile }) {
                let cell = floor(self.bounds.width / 4.0)
                let column = max(0, min(3, Int(tile.center.x / max(1.0, cell))))
                let row = max(0, Int(tile.center.y / RelayFavoritesGrid.rowHeight))
                let to = min(self.tiles.count - 1, row * 4 + column)
                if to != from {
                    self.move(from: from, to: to)
                }
            }
        default:
            guard self.dragged === tile else { return }
            self.dragged = nil
            UIView.animate(withDuration: 0.2) {
                tile.transform = .identity
                self.layoutTiles(except: nil)
            } completion: { _ in
                self.wiggle(tile)
            }
        }
    }
}

/// «Все» under «Из ваших чатов»: every link people sent in the person's chats, newest first; a tap opens it in the
/// browser.
final class RelayChatLinksController: UITableViewController {
    private let links: [StartPageModel.ChatLink]
    private let strings: AgentStrings
    private let now: Double
    var onOpen: ((String) -> Void)?

    init(links: [StartPageModel.ChatLink], strings: AgentStrings, now: Double) {
        self.links = links
        self.strings = strings
        self.now = now
        super.init(style: .insetGrouped)
        self.title = strings.fromYourChats
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.accessibilityIdentifier = "relay-start-chats-list"
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        self.tableView.rowHeight = RelayHubRow.height
        if self.links.isEmpty {
            let label = UILabel()
            label.text = self.strings.noChatLinks
            label.textAlignment = .center
            label.textColor = .secondaryLabel
            self.tableView.backgroundView = label
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return self.links.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let row = RelayStartPageView.chatRow(self.links[indexPath.row], index: indexPath.row, query: "", now: self.now, strings: self.strings) { _ in }
        row.isUserInteractionEnabled = false
        row.separator.isHidden = true
        row.frame = cell.contentView.bounds
        row.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cell.contentView.addSubview(row)
        cell.accessibilityLabel = row.accessibilityLabel
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let url = self.links[indexPath.row].url
        self.dismiss(animated: true) { [weak self] in
            self?.onOpen?(url)
        }
    }
}
