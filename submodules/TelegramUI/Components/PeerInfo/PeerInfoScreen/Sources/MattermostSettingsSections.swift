import Foundation
import UIKit
import Display
import TelegramCore
import TelegramPresentationData

// MATTERMOST: Settings root sections that only hold Telegram-only rows (docs/research/ui-inventory.md §2.1).
// Applied once in the section loop of `settingsItems`.
extension MattermostFeatures {
    static var hiddenSettingsSections: Set<SettingsSection> {
        var result = Set<SettingsSection>()
        if !MattermostFeatures.telegramPrivacy {
            // Phone number / 2FA password suggestions and the Premium grace-period notice.
            result.insert(.phone)
        }
        if !MattermostFeatures.premium {
            // TON wallet; Telegram Premium, Stars, GRAM, Business, Send a Gift.
            result.insert(.wallet)
            result.insert(.payment)
        }
        if !MattermostFeatures.mtprotoProxy {
            result.insert(.proxy)
        }
        if !MattermostFeatures.botWebApps {
            result.insert(.apps)
        }
        if !MattermostFeatures.passport {
            // Passport and Apple Watch.
            result.insert(.extra)
        }
        if !MattermostFeatures.telegramSupport {
            // Ask a Question, Telegram FAQ, Telegram Features: all wait on Telegram's server.
            result.insert(.support)
        }
        return result
    }
}

// MATTERMOST: the icon of the Settings row Saved Posts (Phase 3C). Mattermost saves posts with a
// flag ("flagged posts"), hence the flag.
enum MattermostSettingsIcons {
    private static func agentIcon(_ symbol: String, _ color: UInt32) -> UIImage? {
        guard let tile = renderSettingsIcon(name: "", backgroundColors: [UIColor(rgb: color)]),
              let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))?.withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        return UIGraphicsImageRenderer(size: tile.size).image { _ in
            tile.draw(at: .zero)
            image.draw(at: CGPoint(x: (tile.size.width - image.size.width) / 2, y: (tile.size.height - image.size.height) / 2))
        }
    }

    static let agent = agentIcon("sparkles", 0x5856d6)
    static let models = agentIcon("square.3.stack.3d", 0x007aff)
    static let memory = agentIcon("book.closed.fill", 0xff9500)
    static let skills = agentIcon("bolt.fill", 0x34c759)

    static let savedPosts = renderSettingsIcon(name: "Item List/Icons/Flag", backgroundColors: [UIColor(rgb: 0xff9500)])
    /// Cloud browser: the settings tile (no bundle glyph: an empty name draws the background only) with SF Symbols'
    /// cloud over it.
    static let cloudBrowser: UIImage? = {
        guard let background = renderSettingsIcon(name: "", backgroundColors: [UIColor(rgb: 0x32ade6)]) else {
            return nil
        }
        let glyph = UIImage(systemName: "cloud.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold))?.withTintColor(.white, renderingMode: .alwaysOriginal)
        let renderer = UIGraphicsImageRenderer(size: background.size)
        return renderer.image { _ in
            background.draw(at: .zero)
            if let glyph {
                glyph.draw(at: CGPoint(x: (background.size.width - glyph.size.width) / 2.0, y: (background.size.height - glyph.size.height) / 2.0))
            }
        }
    }()
    /// Home Screen widgets (docs/relay-home-widgets.md): the settings tile with SF Symbols' widget grid.
    static let homeWidgets: UIImage? = {
        guard let background = renderSettingsIcon(name: "", backgroundColors: [UIColor(rgb: 0x34c759)]) else {
            return nil
        }
        let glyph = UIImage(systemName: "square.grid.2x2.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14.0, weight: .semibold))?.withTintColor(.white, renderingMode: .alwaysOriginal)
        let renderer = UIGraphicsImageRenderer(size: background.size)
        return renderer.image { _ in
            background.draw(at: .zero)
            if let glyph {
                glyph.draw(at: CGPoint(x: (background.size.width - glyph.size.width) / 2.0, y: (background.size.height - glyph.size.height) / 2.0))
            }
        }
    }()
    /// Agent progress (docs/relay-agent-progress.md): the settings tile with SF Symbols' list of steps.
    static let agentProgress: UIImage? = {
        guard let background = renderSettingsIcon(name: "", backgroundColors: [UIColor(rgb: 0x5856d6)]) else {
            return nil
        }
        let glyph = UIImage(systemName: "list.bullet.indent", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14.0, weight: .semibold))?.withTintColor(.white, renderingMode: .alwaysOriginal)
        let renderer = UIGraphicsImageRenderer(size: background.size)
        return renderer.image { _ in
            background.draw(at: .zero)
            if let glyph {
                glyph.draw(at: CGPoint(x: (background.size.width - glyph.size.width) / 2.0, y: (background.size.height - glyph.size.height) / 2.0))
            }
        }
    }()
}
