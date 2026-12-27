import Foundation
import Postbox

// MATTERMOST: the markdown of one of the user's own posts that has block structure (headings, lists, tables, quotes,
// code blocks).
//
// A post is shown as text and entities, which can't carry that structure: an edit started from them would send the
// rendered text back (bullets as characters, tables as aligned code). Relay keeps the post's markdown on the message
// (PostConverter), and an edit starts from it as a rich document, so the structure survives the edit.
public final class RelayMarkdownSourceMessageAttribute: MessageAttribute, Equatable {
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public init(decoder: PostboxDecoder) {
        self.markdown = decoder.decodeStringForKey("m", orElse: "")
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeString(self.markdown, forKey: "m")
    }

    public static func ==(lhs: RelayMarkdownSourceMessageAttribute, rhs: RelayMarkdownSourceMessageAttribute) -> Bool {
        return lhs.markdown == rhs.markdown
    }
}
