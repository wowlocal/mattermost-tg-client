import Foundation

/// Mattermost's "Forward" (web app 11.7, `forwardPost`): a new post whose message is the permalink of the forwarded
/// post (`<site URL>/<team>/pl/<post id>`), after an optional comment and a newline; no files are copied. The server
/// adds a `permalink` embed with the forwarded post, which every client renders as a preview. Posts of private
/// channels, DMs and GMs can only be forwarded into their own channel (others couldn't see the preview).
public enum PermalinkForward {
    public struct Message: Equatable, Sendable {
        /// Text before the permalink (empty for a plain forward).
        public var comment: String
        public var url: String
        public var postId: String
    }

    /// The message of a forward of `postId` (`permalink` built by the caller), as the web app writes it.
    public static func message(permalink: String, comment: String = "") -> String {
        let comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return comment.isEmpty ? permalink : comment + "\n" + permalink
    }

    /// Splits a post's message into its comment and the permalink it ends with; nil unless the last line is a
    /// permalink (`http(s)://…/<team>/pl/<26-character id>`, nothing after it).
    public static func parse(_ message: String) -> Message? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        let lastLine: Substring
        let comment: String
        if let newline = trimmed.lastIndex(of: "\n") {
            lastLine = trimmed[trimmed.index(after: newline)...]
            comment = String(trimmed[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            lastLine = trimmed[...]
            comment = ""
        }
        let url = lastLine.trimmingCharacters(in: .whitespaces)
        let lowercased = url.lowercased()
        guard lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://"), !url.contains(" ") else {
            return nil
        }
        let parts = url.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 6, parts[parts.count - 2] == "pl" else {
            return nil
        }
        let postId = String(parts[parts.count - 1])
        guard postId.count == 26, postId.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }) else {
            return nil
        }
        return Message(comment: comment, url: url, postId: postId)
    }

    /// Whether a post of a channel of `sourceChannelType` (`O`, `P`, `D`, `G`) may be forwarded into another
    /// channel: only public channels' posts (the web app offers the post's own channel only for the others).
    public static func canForward(sourceChannelType: String, sourceChannelId: String, targetChannelId: String) -> Bool {
        return sourceChannelType == "O" || sourceChannelId == targetChannelId
    }
}

/// How a forward with its sender's name goes out (docs/relay-forward-copy.md).
public enum ForwardRoute: Equatable, Sendable {
    /// Mattermost's own forward: the permalink (`PermalinkForward`), readable by everyone who can read the source.
    case permalink
    /// The server plugin's copy (`POST /v2/forward`): the text and files posted again by the person forwarding,
    /// marked with the original author (`RelayForwardMarker`), readable by everyone in the target.
    case serverCopy
    /// A copy made by the device (uploaded again): only when the server has no `forward_copy`.
    case copy

    /// A public channel's post, or a post forwarded within its own channel, goes as Mattermost's forward (every client
    /// previews it and everyone who can see the target can open it); a post of a private channel, DM or GM into another
    /// chat goes as the server's copy when the plugin offers it, else as a copy made here (a permalink would be a link
    /// nobody there can open).
    public static func choose(sourceChannelType: String, sourceChannelId: String, targetChannelId: String, serverCopyAvailable: Bool) -> ForwardRoute {
        if PermalinkForward.canForward(sourceChannelType: sourceChannelType, sourceChannelId: sourceChannelId, targetChannelId: targetChannelId) {
            return .permalink
        }
        return serverCopyAvailable ? .serverCopy : .copy
    }
}

/// The server plugin's forward (`POST /plugins/org.relaychat.browser/v2/forward`, plugin 0.16.1): it copies a post's
/// files for a forward (new FileInfo rows over the same stored objects: nothing is uploaded again) and names the
/// original (`RelayForwardMarker`); the device then creates the post itself (`POST /posts`), with the copies.
public enum RelayForwardCopy {
    /// The feature `GET /v2/config` lists while the route is on.
    public static let feature = "forward_copy"
    /// The route, relative to the plugin.
    public static let path = "v2/forward"

    /// Whether a `GET /v2/config` answer offers the route.
    public static func isAvailable(configResponse object: [String: Any]) -> Bool {
        return ((object["features"] as? [Any]) ?? []).contains(where: { ($0 as? String) == RelayForwardCopy.feature })
    }

    /// The request body: the post, the target and the files to copy (nil: all of the post's; empty: none).
    public static func requestBody(postId: String, targetChannelId: String, fileIds: [String]?) -> [String: Any] {
        var body: [String: Any] = ["post_id": postId, "target_channel_id": targetChannelId]
        if let fileIds {
            body["file_ids"] = fileIds
        }
        return body
    }

    /// The route's answer.
    public struct Copy {
        /// The post copied (a permalink forward's linked post when the caller can read it).
        public var sourcePostId: String
        /// Source file id → its copy's id.
        public var fileIdMap: [String: String]
        /// `props.relay_forward` for the new post, as the server wrote it.
        public var marker: [String: Any]
        /// The source's message, as written.
        public var message: String
        /// Relay's media markers of the source, remapped to the copies (`relay_voice`, `relay_round_video`, `relay_videos`).
        public var props: [String: Any]

        public init?(json object: [String: Any]) {
            guard let source = object["source_post_id"] as? String, let marker = object["relay_forward"] as? [String: Any], RelayForwardMarker(propsValue: marker) != nil else {
                return nil
            }
            self.sourcePostId = source
            self.fileIdMap = (object["file_id_map"] as? [String: String]) ?? [:]
            self.marker = marker
            self.message = (object["message"] as? String) ?? ""
            self.props = (object["props"] as? [String: Any]) ?? [:]
        }
    }

    /// An answer that says the server has no such route (an older plugin's unknown route, the route turned off, the
    /// plugin or plugins off): the forward should go another way, not fail. A refusal of this forward (source_not_found,
    /// no_channel, cannot_post…) is an answer, not a missing route.
    public static func isUnsupported(status: Int, body: Data) -> Bool {
        if status == 501 {
            return true
        }
        guard status == 404 || status == 405 else {
            return false
        }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return true
        }
        let error = object["error"] as? String
        return error == "not_found" || error == "forward_disabled" || (error == nil && object["id"] != nil)
    }

    /// The text of a forward with its channel-wide mentions (`@channel`, `@all`, `@here`) kept from notifying the target:
    /// a word joiner after the `@` (invisible; Mattermost's mention parser no longer sees the word). A forward shows
    /// what someone wrote elsewhere; it doesn't page a whole channel again.
    public static func quietingChannelMentions(_ text: String) -> String {
        guard text.contains("@") else {
            return text
        }
        let pattern = "(?<![\\p{L}\\p{N}_.@-])@(?=(?:channel|all|here)(?![\\p{L}\\p{N}_-]))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "@\u{2060}")
    }
}

/// `props.relay_forward` of a post the server plugin copied for a forward:
///
/// ```json
/// "props": {"relay_forward": {"v": 1, "from_user_id": "…", "from_display_name": "…", "from_username": "…",
///           "from_channel_id": "…", "original_post_id": "…", "original_create_at": 1796643029023}}
/// ```
///
/// Relay draws the post as Telegram's forwarded message ("Forwarded from <author>", the original's date); the text and
/// files are the post's own, so clients without this still show them.
public struct RelayForwardMarker: Equatable, Sendable {
    public static let propsKey = "relay_forward"
    /// The longest display name kept.
    public static let maxNameLength = 128

    public var fromUserId: String
    public var fromDisplayName: String
    public var fromUsername: String
    /// The original's channel (only its id: the reader may not be able to open it).
    public var fromChannelId: String
    public var originalPostId: String
    /// Milliseconds; 0 when the marker has none.
    public var originalCreateAt: Int64
    /// The name is a webhook's or bot's override (`override_username`): show it, not the account that posted.
    public var fromOverride: Bool

    public init(fromUserId: String, fromDisplayName: String = "", fromUsername: String = "", fromChannelId: String = "", originalPostId: String, originalCreateAt: Int64 = 0, fromOverride: Bool = false) {
        self.fromUserId = fromUserId
        self.fromDisplayName = fromDisplayName
        self.fromUsername = fromUsername
        self.fromChannelId = fromChannelId
        self.originalPostId = originalPostId
        self.originalCreateAt = originalCreateAt
        self.fromOverride = fromOverride
    }

    /// The marker from `props["relay_forward"]` as JSON (`JSONSerialization` types; a JSON string of it is accepted too).
    /// Nil unless it names a user and a post by Mattermost ids.
    public init?(propsValue: Any?) {
        var object = propsValue as? [String: Any]
        if object == nil, let string = propsValue as? String, let data = string.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let object, let user = object["from_user_id"] as? String, RelayForwardMarker.isId(user),
              let post = object["original_post_id"] as? String, RelayForwardMarker.isId(post) else {
            return nil
        }
        func text(_ key: String) -> String {
            let value = ((object[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return String(value.prefix(RelayForwardMarker.maxNameLength))
        }
        let channel = text("from_channel_id")
        var createAt: Int64 = 0
        if let value = MarkerNumber.value(object["original_create_at"]), value.isFinite, value > 0, value < 1e15 {
            createAt = Int64(value)
        }
        let name = text("from_display_name")
        self.init(fromUserId: user, fromDisplayName: name, fromUsername: text("from_username"), fromChannelId: RelayForwardMarker.isId(channel) ? channel : "", originalPostId: post, originalCreateAt: createAt, fromOverride: (object["from_override"] as? Bool) == true && !name.isEmpty)
    }

    /// The name to show when the author isn't a known user: the display name, else @username.
    public var displayName: String {
        if !self.fromDisplayName.isEmpty {
            return self.fromDisplayName
        }
        return self.fromUsername.isEmpty ? "" : "@" + self.fromUsername
    }

    /// A Mattermost id: 26 lowercase letters and digits.
    static func isId(_ value: String) -> Bool {
        return value.count == 26 && value.allSatisfy { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }
    }
}
