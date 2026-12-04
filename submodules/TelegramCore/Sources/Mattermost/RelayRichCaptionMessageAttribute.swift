import Foundation
import Postbox

// MATTERMOST: the composer document a media caption was made from.
//
// A caption is plain text plus entities: when the composer holds a document with headings, lists, quotes or tables and
// the person attaches a photo or file, the caption keeps the document's text but loses its structure. Relay keeps the
// document on the captioned message (as `RichTextMessageAttribute` keeps it on a rich message), and MattermostSync
// sends it as the post's markdown (`OutgoingRichText`) instead of the flat caption. Only MattermostSync reads it, so the
// pending bubble shows the media and its caption as before; the sent post replaces the message.
public final class RelayRichCaptionMessageAttribute: MessageAttribute, Equatable {
    public let instantPage: InstantPage

    public var associatedPeerIds: [PeerId] {
        return []
    }

    public var associatedMediaIds: [MediaId] {
        return []
    }

    public init(instantPage: InstantPage) {
        self.instantPage = instantPage
    }

    public init(decoder: PostboxDecoder) {
        self.instantPage = decoder.decodeObjectForKey("p", decoder: { InstantPage(decoder: $0) }) as! InstantPage
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeObject(self.instantPage, forKey: "p")
    }

    public static func ==(lhs: RelayRichCaptionMessageAttribute, rhs: RelayRichCaptionMessageAttribute) -> Bool {
        return lhs.instantPage == rhs.instantPage
    }
}
