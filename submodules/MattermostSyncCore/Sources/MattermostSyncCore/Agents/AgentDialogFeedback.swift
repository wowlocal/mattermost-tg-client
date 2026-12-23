import Foundation

/// A local topic ID is only meaningful in its original peer. A missing root
/// must never widen the scope of consent to the entire direct channel.
public struct AgentDialogFeedback: Encodable, Equatable, Sendable {
    public enum Kind: String, Encodable, Sendable {
        case problem, positive
    }

    public static let maxCommentLength = 1000
    public static let maxVoiceBytes = 512 * 1024

    public let kind: Kind
    public let id: String
    public let channelId: String
    public let rootId: String?
    public let comment: String?
    public let voice: Data?

    private enum CodingKeys: String, CodingKey {
        case id, comment, kind
        case voice = "voice_m4a"
        case channelId = "channel_id"
        case rootId = "root_id"
    }

    public init?(id: UUID, channelId: String, threadId: Int64?, kind: Kind = .problem, comment: String, voice: Data? = nil, postId: (Int32) -> String?) {
        self.kind = kind
        self.id = id.uuidString.lowercased()
        self.channelId = channelId
        guard !channelId.isEmpty else { return nil }
        if let threadId {
            guard let localId = Int32(exactly: threadId), localId > 0,
                  let root = postId(localId), !root.isEmpty else { return nil }
            self.rootId = root
        } else {
            self.rootId = nil
        }
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if let voice, !trimmed.isEmpty || voice.isEmpty || voice.count > Self.maxVoiceBytes { return nil }
        self.voice = voice
        self.comment = trimmed.isEmpty ? nil : trimmed
    }

    public var validComment: Bool {
        guard let comment else { return true }
        return !comment.utf8.contains(0) && comment.unicodeScalars.count <= Self.maxCommentLength
    }

    public static func acknowledged(status: Int, body: Data) -> Bool {
        struct Receipt: Decodable { let ok: Bool }
        return (status == 200 || status == 201) && (try? JSONDecoder().decode(Receipt.self, from: body))?.ok == true
    }
}
