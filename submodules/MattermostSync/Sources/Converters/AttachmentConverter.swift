import Foundation
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Plain text plus `TextEntity`s, built piece by piece (ranges are UTF-16 offsets).
struct FormattedTextBuilder {
    /// A picture shown inline in the text (4F: attachment icons), over `range` (its placeholder character).
    struct Icon {
        var range: Range<Int>
        var url: String
        var round: Bool
    }

    private(set) var text = ""
    private(set) var entities: [TextEntity] = []
    private(set) var icons: [Icon] = []
    private var length = 0
    /// How `appendMarkdown` parses (emoticons, inline LaTeX; 3E).
    var markdownOptions: MattermostMarkdown.Options = .default

    var isEmpty: Bool {
        return self.length == 0
    }

    var position: Int {
        return self.length
    }

    mutating func append(_ value: String, _ types: [TextEntityType] = []) {
        let start = self.length
        self.text += value
        self.length += value.utf16.count
        if self.length > start {
            for type in types {
                self.entities.append(TextEntity(range: start ..< self.length, type: type))
            }
        }
    }

    /// Appends Mattermost markdown, with `types` around all of it.
    mutating func appendMarkdown(_ markdown: String, _ types: [TextEntityType] = []) {
        let formatted = MattermostMarkdown.parse(markdown, options: self.markdownOptions)
        let start = self.length
        self.append(formatted.text)
        for entity in formatted.entities {
            self.entities.append(TextEntity(range: (entity.range.lowerBound + start) ..< (entity.range.upperBound + start), type: entity.type))
        }
        if self.length > start {
            for type in types {
                self.entities.append(TextEntity(range: start ..< self.length, type: type))
            }
        }
    }

    /// An inline picture: a placeholder character (`alt`, what plain-text renderers show) the picture replaces.
    mutating func appendIcon(url: String, round: Bool, alt: String) {
        let start = self.length
        self.append(alt)
        self.icons.append(Icon(range: start ..< self.length, url: url, round: round))
    }

    mutating func addEntity(_ type: TextEntityType, from start: Int) {
        if self.length > start {
            self.entities.append(TextEntity(range: start ..< self.length, type: type))
        }
    }

    /// Ends the current paragraph (no leading blank lines).
    mutating func paragraph() {
        if !self.isEmpty && !self.text.hasSuffix("\n\n") {
            self.append(self.text.hasSuffix("\n") ? "\n" : "\n\n")
        }
    }

    mutating func line() {
        if !self.isEmpty && !self.text.hasSuffix("\n") {
            self.append("\n")
        }
    }

    var formatted: FormattedText {
        return FormattedText(text: self.text, entities: self.entities)
    }
}

/// What a tapped attachment button carries (`ReplyMarkupButtonAction.callback` data), so the tap needs
/// no lookup: `POST /posts/{post}/actions/{id}` (with `selected_option` for menus).
public struct MattermostPostActionData: Codable, Equatable {
    public struct Option: Codable, Equatable {
        public var text: String
        public var value: String

        public init(text: String, value: String) {
            self.text = text
            self.value = value
        }
    }

    /// Marks our data among other callback data.
    public var kind: String = "mm-action"
    public var actionId: String
    public var name: String
    public var isSelect: Bool
    public var options: [Option]
    /// `users` or `channels` for dynamic menus.
    public var dataSource: String
    /// Set for actions of ephemeral posts, which are not in the database.
    public var cookie: String

    public init(actionId: String, name: String, isSelect: Bool, options: [Option], dataSource: String, cookie: String) {
        self.actionId = actionId
        self.name = name
        self.isSelect = isSelect
        self.options = options
        self.dataSource = dataSource
        self.cookie = cookie
    }

    func encoded() -> MemoryBuffer {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return MemoryBuffer(data: data)
    }

    public static func decode(_ buffer: MemoryBuffer?) -> MattermostPostActionData? {
        guard let buffer = buffer, let value = try? JSONDecoder().decode(MattermostPostActionData.self, from: buffer.makeData()), value.kind == "mm-action" else {
            return nil
        }
        return value
    }
}

/// What an agent approval button carries (`AgentApprovalPrompt`, docs/relay-post-actions.md): the choice and the
/// fingerprint of the prompt's text when the button was drawn. The command is derived again from the prompt on the
/// server at the tap, which must still have the same text.
public struct MattermostApprovalReplyData: Codable, Equatable {
    /// Marks our data among other callback data.
    public var kind: String = "mm-reply"
    /// `AgentApprovalChoice.rawValue`.
    public var choice: String
    /// `AgentApprovalPrompt.fingerprint` of the prompt's message.
    public var fingerprint: String

    public init(choice: String, fingerprint: String) {
        self.choice = choice
        self.fingerprint = fingerprint
    }

    func encoded() -> MemoryBuffer {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return MemoryBuffer(data: data)
    }

    public static func decode(_ buffer: MemoryBuffer?) -> MattermostApprovalReplyData? {
        guard let buffer = buffer, let value = try? JSONDecoder().decode(MattermostApprovalReplyData.self, from: buffer.makeData()), value.kind == "mm-reply", AgentApprovalChoice(rawValue: value.choice) != nil else {
            return nil
        }
        return value
    }
}

/// Slack-style message attachments (`props.attachments`, from bots and webhooks) → formatted text, buttons
/// and an image (design: rendering gaps, 2C).
///
/// Each attachment becomes a block of text: the pretext, then a quote (Telegram's block quote stands in
/// for the attachment's colour bar, drawn in the attachment's `color`: a custom entity TextFormat applies, 4F) with
/// the author (`author_icon` before it), the title (a link when `title_link` is set; `thumb_url` after it), the
/// text, the fields (`Title: value`) and the footer (`footer_icon` before it). The icons are inline pictures at
/// text size (custom emoji images, `MattermostIconResource`): Telegram has no small picture beside a message's
/// text, and as the message's photo a 75 px thumbnail would be stretched to the bubble's width.
/// Buttons and menus become an inline keyboard; the first `image_url` on the server becomes the message's
/// photo when the post has no files.
enum AttachmentConverter {
    struct Result {
        var replyMarkup: ReplyMarkupMessageAttribute?
        var image: (url: String, width: Int, height: Int)?
    }

    static func attachments(_ props: [String: JSONValue]) -> [[String: JSONValue]] {
        return (props["attachments"]?.arrayValue ?? []).compactMap { $0.objectValue }
    }

    /// Appends the attachments' text to `builder` and returns their buttons and image.
    static func convert(props: [String: JSONValue], images: [String: PostImage], serverURL: String, imageProxy: Bool = false, builder: inout FormattedTextBuilder) -> Result {
        var result = Result()
        var rows: [ReplyMarkupRow] = []
        for attachment in attachments(props) {
            func string(_ key: String) -> String {
                return attachment[key]?.scalarString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let pretext = string("pretext")
            if !pretext.isEmpty {
                builder.paragraph()
                builder.appendMarkdown(pretext)
            }
            builder.paragraph()
            let quoteStart = builder.position
            // Icons only when they can load: on the server itself, or through its image proxy (3E).
            func loadableIcon(_ key: String) -> String? {
                let url = string(key)
                guard !url.isEmpty, let serverURL = URL(string: serverURL), imageProxy || MattermostURLImageResource.sameOriginURL(url, serverURL: serverURL) != nil else {
                    return nil
                }
                return url
            }
            let author = string("author_name")
            if !author.isEmpty {
                if let icon = loadableIcon("author_icon") {
                    builder.appendIcon(url: icon, round: true, alt: "👤")
                    builder.append(" ")
                }
                let link = string("author_link")
                builder.append(author, link.isEmpty ? [.bold] : [.bold, .textUrl(url: link)])
            }
            let title = string("title")
            if !title.isEmpty {
                builder.line()
                let link = string("title_link")
                builder.append(title, link.isEmpty ? [.bold] : [.bold, .textUrl(url: link)])
            }
            // The thumbnail Mattermost shows beside the attachment: at the end of its title (or author) line.
            if !title.isEmpty || !author.isEmpty, let thumb = loadableIcon("thumb_url") {
                builder.append(" ")
                builder.appendIcon(url: thumb, round: false, alt: "🖼")
            }
            let text = string("text")
            if !text.isEmpty {
                builder.line()
                builder.appendMarkdown(text)
            }
            for field in attachment["fields"]?.arrayValue ?? [] {
                guard let field = field.objectValue else {
                    continue
                }
                let fieldTitle = field["title"]?.scalarString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let value = field["value"]?.scalarString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if fieldTitle.isEmpty && value.isEmpty {
                    continue
                }
                builder.line()
                if !fieldTitle.isEmpty {
                    builder.append(fieldTitle, [.bold])
                    if !value.isEmpty {
                        // Short fields on one line; long values below their title, as Mattermost lays them out.
                        builder.append(field["short"]?.boolValue == true || !value.contains("\n") ? ": " : "\n")
                    }
                }
                if !value.isEmpty {
                    builder.appendMarkdown(value)
                }
            }
            var footer = string("footer")
            if let ts = attachment["ts"]?.int64Value, ts > 0 {
                let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ts)), dateStyle: .medium, timeStyle: .short)
                footer = footer.isEmpty ? date : footer + " · " + date
            }
            if !footer.isEmpty {
                builder.line()
                if !string("footer").isEmpty, let icon = loadableIcon("footer_icon") {
                    builder.appendIcon(url: icon, round: false, alt: "🔹")
                    builder.append(" ")
                }
                builder.append(footer, [.italic])
            }
            if builder.position == quoteStart {
                // Nothing but buttons or an image: the fallback text, if any.
                let fallback = string("fallback")
                if !fallback.isEmpty && string("image_url").isEmpty && (attachment["actions"]?.arrayValue ?? []).isEmpty {
                    builder.append(fallback)
                }
            }
            builder.addEntity(.blockQuote, from: quoteStart)
            if let rgb = MattermostCustomEntity.attachmentColor(string("color")) {
                builder.addEntity(.quoteColor(rgb: rgb), from: quoteStart)
            }

            // `image_url` only: `thumb_url` is a small decorative icon that Telegram would blow up to a photo.
            if result.image == nil {
                let url = string("image_url")
                if !url.isEmpty, let size = images[url], size.width > 0, size.height > 0, let serverURL = URL(string: serverURL), imageProxy || MattermostURLImageResource.sameOriginURL(url, serverURL: serverURL) != nil {
                    result.image = (url, size.width, size.height)
                }
            }
            rows.append(contentsOf: self.buttonRows(attachment["actions"]?.arrayValue ?? []))
        }
        if !rows.isEmpty {
            result.replyMarkup = ReplyMarkupMessageAttribute(rows: Array(rows.prefix(PostActionLayout.maxRows)), flags: [.inline], placeholder: nil)
        }
        return result
    }

    /// Buttons two to a row in their order; every menu on its own row (`PostActionLayout`).
    private static func buttonRows(_ actions: [JSONValue]) -> [ReplyMarkupRow] {
        return self.rows(PostActionLayout.rows(actions: JSONValue.array(actions).foundationObject))
    }

    /// Core's buttons as Telegram's inline keyboard rows.
    static func rows(_ rows: [[PostActionButton]], fingerprint: String = "") -> [ReplyMarkupRow] {
        return rows.prefix(PostActionLayout.maxRows).map { row in
            ReplyMarkupRow(buttons: row.map { self.button($0, fingerprint: fingerprint) })
        }
    }

    static func button(_ button: PostActionButton, fingerprint: String = "") -> ReplyMarkupButton {
        var style: ReplyMarkupButton.Style?
        switch button.style {
        case .success:
            style = ReplyMarkupButton.Style(color: .success, iconFileId: nil)
        case .danger:
            style = ReplyMarkupButton.Style(color: .danger, iconFileId: nil)
        case .primary:
            style = ReplyMarkupButton.Style(color: .primary, iconFileId: nil)
        case .plain:
            break
        }
        let action: ReplyMarkupButtonAction
        switch button.kind {
        case let .integration(integration):
            let data = MattermostPostActionData(
                actionId: integration.id,
                name: integration.name,
                isSelect: integration.isSelect,
                options: integration.options.map { MattermostPostActionData.Option(text: $0.text, value: $0.value) },
                dataSource: integration.dataSource,
                cookie: integration.cookie
            )
            action = button.isDisabled ? .disabled : .callback(requiresPassword: false, data: data.encoded())
        case let .reply(_, choice):
            let data = MattermostApprovalReplyData(choice: choice.rawValue, fingerprint: fingerprint)
            action = button.isDisabled ? .disabled : .callback(requiresPassword: false, data: data.encoded())
        case .answered:
            action = .disabled
        }
        return ReplyMarkupButton(title: button.title, titleWhenForwarded: nil, action: action, style: style)
    }
}
