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
    var onAction: ((String, Action) -> Void)?

    init(rows: [Row], theme: RelayAppsTheme) {
        self.rows = rows
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .pageSheet
        if let sheet = self.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.accessibilityIdentifier = "relay-apps-hidden-sheet"
        self.overrideUserInterfaceStyle = self.theme.isDark ? .dark : .light
        self.table.dataSource = self
        self.table.delegate = self
        self.table.rowHeight = UITableView.automaticDimension
        self.table.estimatedRowHeight = 72.0
        self.view.addSubview(self.table)
        let title = UILabel()
        title.text = "Hidden for Now"
        title.font = .systemFont(ofSize: 17.0, weight: .semibold)
        title.textAlignment = .center
        title.frame = CGRect(x: 0.0, y: 0.0, width: 320.0, height: 52.0)
        self.table.tableHeaderView = title
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        self.table.frame = self.view.bounds
    }

    /// "back around 4 Jan", "back today at 14:00", "back tomorrow at 08:00"; nil when only an event can bring it back.
    static func returnText(_ until: Date?, now: Date = Date()) -> String? {
        guard let until, until > now else { return nil }
        let calendar = Calendar.current
        let time = DateFormatter()
        time.dateStyle = .none
        time.timeStyle = .short
        if calendar.isDateInToday(until) {
            return "back today at \(time.string(from: until))"
        }
        if calendar.isDateInTomorrow(until) {
            return "back tomorrow at \(time.string(from: until))"
        }
        let day = DateFormatter()
        day.setLocalizedDateFormatFromTemplate(until.timeIntervalSince(now) < 6 * 86400 ? "EEEE HH:mm" : "d MMM")
        return "back around \(day.string(from: until))"
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return self.rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = self.rows[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        let reason = row.snoozed ? "You asked to be reminded later" : (row.reason ?? "Hidden by its rules")
        content.secondaryText = [reason, RelayAppsHiddenSheet.returnText(row.until), row.bot].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        content.secondaryTextProperties.numberOfLines = 3
        content.secondaryTextProperties.color = .secondaryLabel
        if let picture = row.picture {
            content.image = picture
            content.imageProperties.maximumSize = CGSize(width: 56.0, height: 56.0)
            content.imageProperties.cornerRadius = 10.0
        } else {
            content.image = UIImage(systemName: "square.dashed")
        }
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "relay-hidden-\(row.key)"
        cell.accessoryType = .detailButton
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        self.showActions(for: self.rows[indexPath.row], from: tableView.cellForRow(at: indexPath))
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
