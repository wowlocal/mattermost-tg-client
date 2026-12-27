import Foundation
import UIKit
import RelayBrowserKit

/// What the start page shows while the person types in the bottom address field (docs/relay-browser-v2.md, 3.3; the
/// lab's `start-relay-typing`): «Сайты», «Попросить Виталика · site», «Из ваших чатов», «Поиск». The browser owns the
/// frame (from under the status bar to the bar on the keyboard) and passes the typed text; `provider` makes the
/// suggestions for it.
public final class RelayStartSuggestionsView: UIView {
    /// «dns-shop.ru», «https://…»: the bar opens it rather than searching (review 8).
    static func looksLikeAddress(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.contains(" ") || t.isEmpty {
            return false
        }
        if t.hasPrefix("http://") || t.hasPrefix("https://") {
            return true
        }
        guard let dot = t.lastIndex(of: "."), t.index(after: dot) < t.endIndex else {
            return false
        }
        return t[t.index(after: dot)...].count >= 2
    }

    public var provider: ((String) -> StartSuggestions)?
    public var strings = AgentStrings(.en)
    public var onOpenSite: ((String) -> Void)?
    public var onAsk: ((StartAsk.Chip) -> Void)?
    /// «Поиск»: what was typed, as the address field's Go would take it.
    public var onSearch: ((String) -> Void)?

    private let scrollView = UIScrollView()
    private var suggestions: StartSuggestions?
    private var views: [(header: RelayHubHeader, content: UIView)] = []
    private var now: Double = 0.0

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.accessibilityIdentifier = "relay-browser-start-typing"
        self.backgroundColor = RelayHubPalette.background
        self.scrollView.alwaysBounceVertical = true
        self.scrollView.keyboardDismissMode = .none
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.addSubview(self.scrollView)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    /// The typed text changed (or the view is shown again).
    public func update(query: String) {
        guard let provider = self.provider else {
            return
        }
        let suggestions = provider(query)
        guard suggestions != self.suggestions else {
            return
        }
        self.suggestions = suggestions
        self.now = Date().timeIntervalSince1970
        self.accessibilityLanguage = self.strings.language.rawValue
        self.rebuild()
    }

    public var query: String {
        return self.suggestions?.query ?? ""
    }

    /// The sections and their rows (the debug remote's `startTyping`).
    public var debugSections: [[String: Any]] {
        return (self.suggestions?.debugSections(self.strings, now: self.now) ?? []).map { ["name": $0.name, "rows": $0.rows] }
    }

    private var builtStyle: UIUserInterfaceStyle?

    private func rebuild() {
        self.builtStyle = self.traitCollection.userInterfaceStyle
        for entry in self.views {
            entry.header.removeFromSuperview()
            entry.content.removeFromSuperview()
        }
        self.views = []
        guard let suggestions = self.suggestions else {
            return
        }
        let strings = self.strings
        let query = suggestions.query
        let titleFont = RelayTextSize.font(15.5, weight: .medium)
        let detailFont = RelayTextSize.font(13.0)
        for section in suggestions.sections {
            switch section {
            case let .sites(rows):
                let header = RelayHubHeader(title: strings.sites, action: nil, identifier: "relay-typing-sites")
                let views = rows.enumerated().map { index, site -> RelayHubRow in
                    let row = RelayHubRow(
                        icon: RelayHubBadgeView(badge: SiteBadge.of(url: site.url, title: site.title), size: 34.0, radius: 9.0, font: 15.0),
                        title: RelayHubRow.highlighted(site.display, query: query, font: titleFont, color: RelayHubPalette.text, highlight: RelayHubPalette.link),
                        detail: NSAttributedString(string: strings.siteDetail(site, now: self.now), attributes: [.font: detailFont, .foregroundColor: RelayHubPalette.muted]),
                        trailing: "↗",
                        identifier: "relay-typing-site-\(index)"
                    )
                    let url = site.url
                    row.addAction(UIAction { [weak self] _ in self?.onOpenSite?(url) }, for: .touchUpInside)
                    return row
                }
                self.views.append((header, RelayHubRowsBox(rows: views)))
            case let .ask(bot, site, chips):
                let header = RelayHubHeader(title: strings.askBot(bot) + " · " + site, action: nil, identifier: "relay-typing-ask")
                let view = RelayHubChips(labels: chips.map { strings.askChipLabel($0, withSite: false) }, bold: true, identifiers: chips.map { "relay-typing-ask-\($0.action.rawValue)" }) { [weak self] index in
                    self?.onAsk?(chips[index])
                }
                self.views.append((header, view))
            case let .chatLinks(links):
                let header = RelayHubHeader(title: strings.fromYourChats, action: nil, identifier: "relay-typing-chats")
                let rows = links.enumerated().map { index, link in
                    return RelayStartPageView.chatRow(link, index: index, query: query, now: nil, strings: strings) { [weak self] url in
                        self?.onOpenSite?(url)
                    }
                }
                self.views.append((header, RelayHubRowsBox(rows: rows)))
            case let .search(queries):
                let header = RelayHubHeader(title: strings.search, action: nil, identifier: "relay-typing-search")
                let rows = queries.enumerated().map { index, text -> RelayHubRow in
                    let icon = UIImageView(image: UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold)))
                    icon.contentMode = .center
                    icon.tintColor = .white
                    icon.backgroundColor = RelayHubPalette.muted2
                    icon.layer.cornerRadius = 9.0
                    icon.layer.cornerCurve = .continuous
                    icon.clipsToBounds = true
                    let row = RelayHubRow(
                        icon: icon,
                        title: RelayHubRow.highlighted(text, query: query, font: titleFont, color: RelayHubPalette.text, highlight: RelayHubPalette.link),
                        detail: NSAttributedString(string: RelayStartSuggestionsView.looksLikeAddress(text) ? strings.openAddress : strings.searchDuckDuckGo, attributes: [.font: detailFont, .foregroundColor: RelayHubPalette.muted]),
                        trailing: nil,
                        identifier: "relay-typing-search-\(index)"
                    )
                    row.addAction(UIAction { [weak self] _ in self?.onSearch?(text) }, for: .touchUpInside)
                    return row
                }
                self.views.append((header, RelayHubRowsBox(rows: rows)))
            }
        }
        if self.views.isEmpty {
            // Nothing to suggest (no sites, no links in the chats): a line saying what the field takes, not a blank
            // sheet (pipeline BROW-043).
            let header = RelayHubHeader(title: strings.search, action: nil, identifier: "relay-typing-hint")
            let hint = UILabel()
            hint.text = strings.typingHint
            hint.numberOfLines = 0
            hint.font = detailFont
            hint.textColor = RelayHubPalette.muted
            hint.accessibilityIdentifier = "relay-typing-hint-text"
            self.views.append((header, hint))
        }
        for entry in self.views {
            self.scrollView.addSubview(entry.header)
            self.scrollView.addSubview(entry.content)
        }
        self.setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let builtStyle = self.builtStyle, builtStyle != self.traitCollection.userInterfaceStyle {
            self.rebuild()
        }
        let bounds = self.bounds
        self.scrollView.frame = bounds
        let side: CGFloat = 12.0
        let width = min(bounds.width - 2.0 * side, 600.0)
        let x = floor((bounds.width - width) / 2.0)
        var y: CGFloat = 18.0
        for entry in self.views {
            entry.header.frame = CGRect(x: x + 4.0, y: y, width: width - 8.0, height: RelayHubHeader.height)
            y += RelayHubHeader.height + 10.0
            let height: CGFloat
            if let box = entry.content as? RelayHubRowsBox {
                height = box.height
            } else if let chips = entry.content as? RelayHubChips {
                height = chips.height(width: width)
            } else if let label = entry.content as? UILabel {
                height = ceil(label.sizeThatFits(CGSize(width: width - 8.0, height: .greatestFiniteMagnitude)).height)
            } else {
                height = 0.0
            }
            entry.content.frame = entry.content is UILabel ? CGRect(x: x + 4.0, y: y, width: width - 8.0, height: height) : CGRect(x: x, y: y, width: width, height: height)
            y += height + 22.0
        }
        self.scrollView.contentSize = CGSize(width: bounds.width, height: y)
    }
}
