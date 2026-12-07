import Foundation
import UIKit

/// "Hidden for now" (design §5.1): the tiles relevance took off the Apps tab, each with its picture, name and bot,
/// the bot's reason and when it comes back. A row's actions: Show Now (until midnight on this device), Always Show
/// (pin), End Snooze for a snooze, and Open.
@MainActor
final class RelayAppsHiddenSheet: UIViewController, UITableViewDataSource, UITableViewDelegate {
    struct Row {
        var key: String
        var title: String
        var bot: String
        var reason: String?
        var until: Date?
        var snoozed: Bool
        var picture: UIImage?
        /// "back …" (RelevanceReturn, SPEC §5): nil when it will not show again at `until`, or the reason says when.
        var returns: String? = nil
    }

    enum Action {
        case showNow
        case alwaysShow
        case endSnooze
        case open
    }

    private(set) var rows: [Row]
    private let theme: RelayAppsTheme
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    /// The drawer's handle (40 × 5), not the system grabber (QA review 38).
    private let handle = UIView()
    /// An opaque backing under everything: on iOS 26 the sheet's glass showed through the view's own background colour
    /// (the tab blurred behind the rows in dark; QA review 38).
    private let backing = UIView()
    private let titleLabel = UILabel()
    var onAction: ((String, Action) -> Void)?

    static let headerHeight: CGFloat = 56.0
    static let rowHeight: CGFloat = 104.0
    static let thumbnail = CGSize(width: 76.0, height: 84.0)

    init(rows: [Row], theme: RelayAppsTheme) {
        self.rows = rows
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .pageSheet
        if let sheet = self.sheetPresentationController {
            // As tall as its rows (QA review 38: one row in a half-screen sheet), at most the large detent.
            let content = RelayAppsHiddenSheet.headerHeight + CGFloat(max(1, rows.count)) * RelayAppsHiddenSheet.rowHeight + 28.0
            if #available(iOS 16.0, *) {
                sheet.detents = [.custom(identifier: .init("relay-hidden-content")) { context in
                    min(content, context.maximumDetentValue)
                }, .large()]
            } else {
                sheet.detents = [.medium(), .large()]
            }
            sheet.prefersGrabberVisible = false
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.accessibilityIdentifier = "relay-apps-hidden-sheet"
        self.overrideUserInterfaceStyle = self.theme.isDark ? .dark : .light
        // Opaque (QA review 38: the tab blurred through behind the subtitle).
        let ground = RelayAppsHiddenSheet.ground(dark: self.theme.isDark)
        self.view.backgroundColor = ground
        self.backing.backgroundColor = ground
        self.backing.isUserInteractionEnabled = false
        self.view.insertSubview(self.backing, at: 0)
        self.table.backgroundColor = ground
        self.table.dataSource = self
        self.table.delegate = self
        self.table.rowHeight = RelayAppsHiddenSheet.rowHeight
        self.table.contentInset.top = 0.0
        self.table.sectionHeaderHeight = 0.0
        if #available(iOS 15.0, *) {
            self.table.sectionHeaderTopPadding = 0.0
        }
        self.table.tableHeaderView = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.01))
        self.view.addSubview(self.table)
        self.handle.backgroundColor = self.theme.isDark ? UIColor(white: 1.0, alpha: 0.35) : UIColor(white: 0.0, alpha: 0.2)
        self.handle.layer.cornerRadius = 2.5
        self.view.addSubview(self.handle)
        self.titleLabel.text = "Hidden for Now"
        self.titleLabel.font = .systemFont(ofSize: 17.0, weight: .semibold)
        self.titleLabel.textAlignment = .center
        self.titleLabel.textColor = .label
        self.view.addSubview(self.titleLabel)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = self.view.bounds.width
        self.backing.frame = self.view.bounds.insetBy(dx: 0.0, dy: -40.0)
        self.handle.frame = CGRect(x: floor((width - 40.0) / 2.0), y: 8.0, width: 40.0, height: 5.0)
        self.titleLabel.frame = CGRect(x: 16.0, y: 18.0, width: width - 32.0, height: 30.0)
        // The rows start under the title (it overlapped the first row's card).
        self.table.frame = CGRect(x: 0.0, y: RelayAppsHiddenSheet.headerHeight, width: width, height: max(0.0, self.view.bounds.height - RelayAppsHiddenSheet.headerHeight))
    }

    /// The row's second line: the reason, then the return and the bot; each phrase kept whole (no break inside
    /// "back Mon 8:00 AM"; QA review 38).
    static func subtitle(reason: String, returns: String?, bot: String) -> String {
        let keep = { (text: String) in text.replacingOccurrences(of: " ", with: "\u{00A0}") }
        let tail = [returns.map(keep), bot.isEmpty ? nil : keep(bot)].compactMap { $0 }.joined(separator: " · ")
        return tail.isEmpty ? reason : reason + "\n" + tail
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return self.rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = self.rows[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        // A concrete colour in a background configuration: the list's default cell background is glass on iOS 26.
        var background = UIBackgroundConfiguration.listGroupedCell()
        background.backgroundColor = RelayAppsHiddenSheet.card(dark: self.theme.isDark)
        cell.backgroundConfiguration = background
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        content.textProperties.font = .systemFont(ofSize: 16.0, weight: .semibold)
        let reason = row.snoozed ? "You asked to be reminded later" : (row.reason ?? "Hidden by its rules")
        content.secondaryText = RelayAppsHiddenSheet.subtitle(reason: reason, returns: row.returns, bot: row.bot)
        content.secondaryTextProperties.numberOfLines = 3
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.font = .systemFont(ofSize: 13.0)
        content.textToSecondaryTextVerticalPadding = 3.0
        // The widget's picture, framed at a readable size (QA review 38: it was a frameless ~30 pt render).
        content.image = RelayAppsHiddenSheet.framed(row.picture, dark: self.theme.isDark)
        content.imageProperties.maximumSize = RelayAppsHiddenSheet.thumbnail
        content.imageProperties.reservedLayoutSize = RelayAppsHiddenSheet.thumbnail
        content.imageToTextPadding = 14.0
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "relay-hidden-\(row.key)"
        cell.accessoryType = .detailButton
        return cell
    }

    /// The sheet's ground and a row's card: the grouped list's colours, resolved for the theme (opaque).
    static func ground(dark: Bool) -> UIColor {
        return UIColor.systemGroupedBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
    }

    static func card(dark: Bool) -> UIColor {
        return UIColor.secondarySystemGroupedBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
    }

    /// The picture on a rounded card with a hairline, scaled to fit the thumbnail; a dashed square without one.
    static func framed(_ picture: UIImage?, dark: Bool) -> UIImage? {
        let size = RelayAppsHiddenSheet.thumbnail
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            let card = UIBezierPath(roundedRect: rect, cornerRadius: 12.0)
            (dark ? UIColor(white: 0.20, alpha: 1.0) : UIColor(white: 0.95, alpha: 1.0)).setFill()
            card.fill()
            if let picture, picture.size.width > 0.0, picture.size.height > 0.0 {
                let scale = min(rect.width / picture.size.width, rect.height / picture.size.height)
                let drawn = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
                UIGraphicsGetCurrentContext()?.saveGState()
                card.addClip()
                picture.draw(in: CGRect(x: rect.midX - drawn.width / 2.0, y: rect.midY - drawn.height / 2.0, width: drawn.width, height: drawn.height))
                UIGraphicsGetCurrentContext()?.restoreGState()
            } else if let symbol = UIImage(systemName: "square.dashed")?.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) {
                symbol.draw(in: CGRect(x: rect.midX - 14.0, y: rect.midY - 14.0, width: 28.0, height: 28.0))
            }
            (dark ? UIColor(white: 1.0, alpha: 0.18) : UIColor(white: 0.0, alpha: 0.12)).setStroke()
            card.lineWidth = 1.0
            card.stroke()
        }
    }

    func tableView(_ tableView: UITableView, accessoryButtonTappedForRowWith indexPath: IndexPath) {
        self.showActions(for: self.rows[indexPath.row], from: tableView.cellForRow(at: indexPath))
    }

    private func showActions(for row: Row, from source: UIView?) {
        let alert = UIAlertController(title: row.title, message: row.reason, preferredStyle: .actionSheet)
        if row.snoozed {
            alert.addAction(UIAlertAction(title: "End Snooze", style: .default) { [weak self] _ in self?.act(row.key, .endSnooze) })
        }
        alert.addAction(UIAlertAction(title: "Show Now", style: .default) { [weak self] _ in self?.act(row.key, .showNow) })
        alert.addAction(UIAlertAction(title: "Always Show", style: .default) { [weak self] _ in self?.act(row.key, .alwaysShow) })
        alert.addAction(UIAlertAction(title: "Open", style: .default) { [weak self] _ in self?.act(row.key, .open) })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = source ?? self.view
            popover.sourceRect = source?.bounds ?? self.view.bounds
        }
        self.present(alert, animated: true)
    }

    /// Runs an action (the debug remote calls it too) and closes the sheet.
    func act(_ key: String, _ action: Action) {
        self.dismiss(animated: true) { [onAction] in
            onAction?(key, action)
        }
    }
}
