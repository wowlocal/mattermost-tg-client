import Foundation
import Postbox
import TelegramCore
import TextFormat
import MattermostSyncCore
import MattermostSync

// MATTERMOST: a photo or file caption made from a composer document (headings, lists, quotes, tables).
//
// The attach menu starts the caption from the composer's text, which keeps the document's words and inline formatting
// but not its structure. When the photos or files are sent, Relay reads the composer's document
// (`relayCaptionDocumentForSend`, before the composer is cleared) and gives it to the captioned photo or file message
// while the caption is still the document's text (`RichCaption.captionMatchesDocument`); MattermostSync posts its
// markdown. A caption edited in the media picker goes as typed. The document is passed along with the send, never kept
// on the controller, so a later send can't pick up an old one.
extension ChatControllerImpl {
    /// The composer's document, when its structure can't be a caption (Relay only).
    func relayCaptionDocumentForSend() -> ChatInputContent? {
        let content = self.presentationInterfaceState.interfaceState.effectiveInputState.content
        guard RelayPremium.unlocks(.richFormatting), !content.isEmpty, !content.isEntityExpressible(options: []) else {
            return nil
        }
        return content
    }

    func relayAttachingRichCaption(_ messages: [EnqueueMessage], document: ChatInputContent?) -> [EnqueueMessage] {
        guard let document else {
            return messages
        }
        let documentText = attributedString(from: document).string
        var attached = false
        return messages.map { message -> EnqueueMessage in
            guard !attached, case let .message(text, attributes, _, mediaReference, _, _, _, _, _, _) = message,
                  let media = mediaReference?.media, media is TelegramMediaImage || media is TelegramMediaFile,
                  !attributes.contains(where: { $0 is RelayRichCaptionMessageAttribute }),
                  RichCaption.captionMatchesDocument(caption: text, documentText: documentText) else {
                return message
            }
            attached = true
            let page = instantPage(from: document)
            return message.withUpdatedAttributes { attributes in
                return attributes + [RelayRichCaptionMessageAttribute(instantPage: page)]
            }
        }
    }
}

// MATTERMOST: the length of a rich message as the post it becomes.
extension ChatControllerNode {
    /// `(length, limit)` when a new rich message (headings, lists, tables, …) is longer, as Mattermost markdown, than
    /// the server's MaxPostSize (`UserLimits.maxMessageLength` in Relay). Mentions count as their names here, which is
    /// close enough for a limit in the thousands.
    func relayRichMessageOverLimit(_ content: ChatInputContent, isNewMessage: Bool) -> (Int, Int)? {
        guard RelayPremium.unlocks(.richFormatting), isNewMessage, !content.isEmpty, !content.isEntityExpressible() else {
            return nil
        }
        let limit = Int(self.context.userLimits.maxMessageLength)
        let length = OutgoingPostText.postLength(OutgoingRichText.markdown(page: instantPage(from: content), username: { _ in nil }))
        return length > limit ? (length, limit) : nil
    }
}
