import Foundation
import Postbox

// MATTERMOST: a Mattermost system post's service message in each language Relay words them in (CHAT-028).
//
// Telegram words its service messages when it draws them, in the interface language of the moment; a Mattermost system
// post («… joined the channel.») is stored as Telegram's custom-text action, whose text is fixed when the post syncs.
// Without this, messages synced while Telegram was English stayed English after a switch to Russian, beside newer
// Russian ones. MattermostSync words the post in both languages (with the names, mentions and rendered values it
// resolves at sync) and keeps them here; the action's own text is the language of the sync, for any reader that does
// not know the attribute. `universalServiceMessageString` draws the variant of Telegram's current language.
public final class RelayServiceTextMessageAttribute: MessageAttribute, Equatable {
    public struct Variant: Equatable {
        public let text: String
        public let entities: [MessageTextEntity]

        public init(text: String, entities: [MessageTextEntity]) {
            self.text = text
            self.entities = entities
        }
    }

    public let english: Variant
    public let russian: Variant

    public var associatedPeerIds: [PeerId] {
        var result: [PeerId] = []
        for entity in self.english.entities + self.russian.entities {
            if case let .TextMention(peerId) = entity.type, !result.contains(peerId) {
                result.append(peerId)
            }
        }
        return result
    }

    public var associatedMediaIds: [MediaId] {
        return []
    }

    public init(english: Variant, russian: Variant) {
        self.english = english
        self.russian = russian
    }

    public init(decoder: PostboxDecoder) {
        self.english = Variant(text: decoder.decodeStringForKey("et", orElse: ""), entities: decoder.decodeObjectArrayWithDecoderForKey("ee"))
        self.russian = Variant(text: decoder.decodeStringForKey("rt", orElse: ""), entities: decoder.decodeObjectArrayWithDecoderForKey("re"))
    }

    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeString(self.english.text, forKey: "et")
        encoder.encodeObjectArray(self.english.entities, forKey: "ee")
        encoder.encodeString(self.russian.text, forKey: "rt")
        encoder.encodeObjectArray(self.russian.entities, forKey: "re")
    }

    /// The variant for Telegram's interface language (`strings.baseLanguageCode`): Russian for "ru", "ru-…", "ru_…",
    /// else English (the rule of `RelayInterfaceLanguage`).
    public func variant(languageCode: String?) -> Variant {
        let code = (languageCode ?? "").lowercased()
        if code == "ru" || code.hasPrefix("ru-") || code.hasPrefix("ru_") {
            return self.russian
        }
        return self.english
    }

    public static func ==(lhs: RelayServiceTextMessageAttribute, rhs: RelayServiceTextMessageAttribute) -> Bool {
        return lhs.english == rhs.english && lhs.russian == rhs.russian
    }
}
