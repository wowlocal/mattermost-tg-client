import Foundation
import UIKit
import Display
import TelegramCore
import AccountContext

// MATTERMOST: apps in chats (docs/relay-nav-activity-hub.md §4). Telegram's bot-menu slot at the composer's left
// (`menuButton`) shows Relay's Apps entry when Telegram has no menu of its own there: a small Apps icon in an ordinary
// chat (hidden while the keyboard is up), a labelled "Apps" pill in a DM with a bot that has apps for the person (also
// in its forum's topics). TelegramUI installs the decision and the tap (it knows the apps and the menus).

public enum RelayComposerAppsMode: Equatable {
    case none
    /// The ordinary chat's icon: the launcher menu.
    case icon
    /// The bot DM's pill: that bot's apps and widgets; `dot` when one of its apps has a badge.
    case pill(title: String, dot: Bool)
}

/// Process-wide hooks, not per account: the root controller of the account last made installs them
/// (`RelayAppsLauncher.install`) and they answer `.none` for a chat of another account, so with several accounts signed
/// in only the active one's chats show the Apps entry (the root is made again when the account changes).
public enum RelayComposerApps {
    /// What the slot shows for the chat with `peer` (nil: a chat without a single peer) in `chatController` (nil: a
    /// panel outside a chat screen, such as a media caption).
    public static var mode: (_ context: AccountContext, _ peer: EnginePeer?, _ chatController: ViewController?) -> RelayComposerAppsMode = { _, _, _ in .none }
    /// The slot was tapped: `sourceView` is the button, `chatController` the chat it is in.
    public static var tapped: (_ context: AccountContext, _ peer: EnginePeer?, _ sourceView: UIView, _ chatController: ViewController?) -> Void = { _, _, _, _ in }
    /// The slot's button of the chat on screen, for the debug remote (`nav do=composer-apps`).
    /// VoiceOver's word for the pill's dot, in the interface's language (pipeline CHAT-027: it was English «new»).
    public static var newLabel: () -> String = { "new" }
    public static weak var visibleButton: UIView?
    public static var visibleMode: RelayComposerAppsMode = .none
}
