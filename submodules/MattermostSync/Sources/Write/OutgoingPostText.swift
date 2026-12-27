import Foundation
import Postbox
import TelegramCore
import MattermostSyncCore

/// The Mattermost markdown of an outgoing message: its text and entities (`OutgoingText`), or the document it carries —
/// a rich message (`RichTextMessageAttribute`, its text is empty) or a photo or file caption made from a composer
/// document (`RelayRichCaptionMessageAttribute`, which stands for the flat caption).
public enum OutgoingPostText {
    public static func markdown(text: String, attributes: [MessageAttribute], username: @escaping (PeerId) -> String?) -> String {
        let entities = (attributes.first(where: { $0 is TextEntitiesMessageAttribute }) as? TextEntitiesMessageAttribute)?.entities ?? []
        var markdown = OutgoingText.markdown(text: text, entities: entities, username: username)
        if let caption = attributes.first(where: { $0 is RelayRichCaptionMessageAttribute }) as? RelayRichCaptionMessageAttribute {
            let captionMarkdown = OutgoingRichText.markdown(page: caption.instantPage, username: username)
            if !captionMarkdown.isEmpty {
                markdown = captionMarkdown
            }
        }
        if let rich = attributes.first(where: { $0 is RichTextMessageAttribute }) as? RichTextMessageAttribute {
            let richMarkdown = OutgoingRichText.markdown(page: rich.instantPage, username: username)
            markdown = [markdown, richMarkdown].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        return markdown
    }

    /// The markdown of an edited message: the edited document when the edit has one, else its text and entities.
    public static func editMarkdown(text: String, entities: [MessageTextEntity], richText: RichTextMessageAttribute?, username: @escaping (PeerId) -> String?) -> String {
        if let richText {
            return OutgoingRichText.markdown(page: richText.instantPage, username: username)
        }
        return OutgoingText.markdown(text: text, entities: entities, username: username)
    }

    /// The server's `MaxPostSize`, as the synthetic configuration stores it (`message_length_limit`), else Mattermost's
    /// default.
    static func maxPostSize(transaction: Transaction) -> Int {
        let configuration = transaction.getPreferencesEntry(key: PreferencesKeys.appConfiguration)?.get(AppConfiguration.self)
        if let value = configuration?.data?["message_length_limit_default"] as? Double, value > 0 {
            return Int(value)
        }
        return SyntheticConfiguration.defaultMaxPostSize
    }

    /// The length Mattermost measures a post's `message` in (`MaxPostSize` counts Unicode code points).
    public static func postLength(_ markdown: String) -> Int {
        return markdown.unicodeScalars.count
    }
}
