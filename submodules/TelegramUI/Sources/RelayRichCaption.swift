import Foundation
import Postbox
import TelegramCore
import TextFormat
import MattermostSyncCore

// MATTERMOST: a photo or file caption made from a composer document (headings, lists, quotes, tables).
//
// The attach menu starts the caption from the composer's text, which keeps the document's words and inline formatting
// but not its structure. When the menu opens, Relay remembers the document; the captioned message it sends gets the
// document (`RelayRichCaptionMessageAttribute`) as long as the caption is still the document's text
// (`RichCaption.captionMatchesDocument`), and MattermostSync posts its markdown. A caption edited in the media picker
// goes as typed.
extension ChatControllerImpl {
    func relayRememberCaptionDocument(_ content: ChatInputContent) {
        if RelayPremium.unlocks(.richFormatting), !content.isEmpty, !content.isEntityExpressible(options: []) {
            self.relayCaptionDocument = content
        } else {
            self.relayCaptionDocument = nil
        }
    }

    func relayAttachingRichCaption(_ messages: [EnqueueMessage]) -> [EnqueueMessage] {
        guard let document = self.relayCaptionDocument else {
            return messages
        }
        let documentText = attributedString(from: document).string
        var attached = false
        let result = messages.map { message -> EnqueueMessage in
            guard !attached, case let .message(text, attributes, _, mediaReference, _, _, _, _, _, _) = message, mediaReference != nil,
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
        if attached {
            self.relayCaptionDocument = nil
        }
        return result
    }
}
