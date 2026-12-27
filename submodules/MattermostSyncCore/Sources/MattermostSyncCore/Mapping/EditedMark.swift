import Foundation

/// Telegram's «edited» mark for a post the server says was edited (`edit_at > 0`): shown, or kept hidden
/// (`EditedMessageAttribute.isHidden`).
///
/// Hidden when the edit is how the post works rather than a change of what someone said:
/// - an agent's progress post (`props.relay_progress`): it is edited to show each step;
/// - a bot's widget card (`props.relay_widget`, GENU-210): the bot patches the card and its caption when a button is
///   tapped or the state settles. Telegram never marks a bot's inline-keyboard answers as edited.
/// A person's edited post keeps the mark, also when it carries such props.
public enum EditedMark {
    public static func isHidden(isBotAuthor: Bool, hasProgress: Bool, hasWidgetProps: Bool) -> Bool {
        if hasProgress {
            return true
        }
        return isBotAuthor && hasWidgetProps
    }
}
