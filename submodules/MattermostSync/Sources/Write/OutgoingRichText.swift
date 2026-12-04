import Foundation
import Postbox
import TelegramCore
import MattermostSyncCore

/// A rich message (`RichTextMessageAttribute`: the composer's headings, lists, tables, quotes, code blocks, formulas,
/// media, …; the message's own text is empty) → Mattermost markdown (`RichMarkdown`). What markdown has no syntax for
/// keeps its text: underline, spoilers, highlights, sub/superscript and custom emoji (their emoji) are plain text,
/// details blocks are a bold title over their content, maps and embeds are links. Photos, videos and files in the
/// document go as the post's files (`pageMedia(of:)`), their captions stay in the text.
public enum OutgoingRichText {
    public static func markdown(page: InstantPage, username: @escaping (PeerId) -> String?) -> String {
        return RichMarkdown.markdown(from: self.blocks(page.blocks, media: page.media, username: username))
    }

    /// The photos and files of a rich message's document, in document order: uploaded with the post after the
    /// message's own media (`PostSender.upload`).
    public static func pageMedia(of message: Message) -> [Media] {
        guard let attribute = message.attributes.first(where: { $0 is RichTextMessageAttribute }) as? RichTextMessageAttribute else {
            return []
        }
        let page = attribute.instantPage
        var result: [Media] = []
        var seen = Set<MediaId>()
        func visit(_ blocks: [InstantPageBlock]) {
            for block in blocks {
                switch block {
                case let .image(id, _, _, _, _), let .video(id, _, _, _, _), let .audio(id, _), let .document(id, _):
                    if let media = page.media[id], media is TelegramMediaImage || media is TelegramMediaFile, seen.insert(id).inserted {
                        result.append(media)
                    }
                case let .collage(items, _), let .slideshow(items, _):
                    visit(items)
                case let .blockQuote(inner, _, _), let .details(_, inner, _):
                    visit(inner)
                case let .list(items, _):
                    for case let .blocks(inner, _, _) in items {
                        visit(inner)
                    }
                case let .cover(inner):
                    visit([inner])
                default:
                    break
                }
            }
        }
        visit(page.blocks)
        return result
    }

    // MARK: Blocks

    private static func blocks(_ blocks: [InstantPageBlock], media: [MediaId: Media], username: @escaping (PeerId) -> String?) -> [RichMarkdownBlock] {
        return blocks.flatMap { self.blocks(of: $0, media: media, username: username) }
    }

    private static func blocks(of block: InstantPageBlock, media: [MediaId: Media], username: @escaping (PeerId) -> String?) -> [RichMarkdownBlock] {
        func inline(_ text: RichText) -> FormattedText {
            return self.formatted(text, username: username)
        }
        func caption(_ caption: InstantPageCaption) -> [RichMarkdownBlock] {
            var result: [RichMarkdownBlock] = [.paragraph(inline(caption.text))]
            if case .empty = caption.credit {
            } else {
                result.append(.paragraph(inline(caption.credit)))
            }
            return result
        }
        func mediaBlock(id: MediaId, caption captionValue: InstantPageCaption, label: String) -> [RichMarkdownBlock] {
            // Uploaded as one of the post's files: the caption is enough. A medium that isn't there (never the case for
            // the composer's documents) leaves a label, so nothing disappears without a trace.
            if media[id] == nil {
                return [.paragraph(FormattedText(text: "[\(label)]"))] + caption(captionValue)
            }
            return caption(captionValue)
        }
        switch block {
        case .unsupported, .anchor, .channelBanner:
            return []
        case let .title(text):
            return [.heading(level: 1, text: inline(text))]
        case let .subtitle(text), let .header(text):
            return [.heading(level: 2, text: inline(text))]
        case let .subheader(text):
            return [.heading(level: 3, text: inline(text))]
        case let .heading(text, level):
            return [.heading(level: Int(level), text: inline(text))]
        case let .authorDate(author, _):
            return [.paragraph(inline(author))]
        case let .paragraph(text), let .kicker(text), let .footer(text):
            return [.paragraph(inline(text))]
        case let .thinking(text):
            return [.quote(blocks: [.paragraph(inline(text))], attribution: FormattedText(text: ""))]
        case let .formula(latex):
            return [.formula(latex: latex)]
        case let .preformatted(text, language):
            return [.code(text: inline(text).text, language: language)]
        case .divider:
            return [.divider]
        case let .list(items, ordered):
            let listItems = items.compactMap { item -> RichMarkdownListItem? in
                switch item {
                case let .text(text, _, checked):
                    return RichMarkdownListItem(blocks: [.paragraph(inline(text))], checked: checked)
                case let .blocks(inner, _, checked):
                    return RichMarkdownListItem(blocks: self.blocks(inner, media: media, username: username), checked: checked)
                case .unknown:
                    return nil
                }
            }
            return [.list(ordered: ordered, items: listItems)]
        case let .blockQuote(inner, caption, _):
            return [.quote(blocks: self.blocks(inner, media: media, username: username), attribution: inline(caption))]
        case let .pullQuote(text, caption):
            return [.quote(blocks: [.paragraph(inline(text))], attribution: inline(caption))]
        case let .image(id, captionValue, _, _, _):
            return mediaBlock(id: id, caption: captionValue, label: "Photo")
        case let .video(id, captionValue, _, _, _):
            return mediaBlock(id: id, caption: captionValue, label: "Video")
        case let .audio(id, captionValue):
            return mediaBlock(id: id, caption: captionValue, label: "Audio")
        case let .document(id, captionValue):
            return mediaBlock(id: id, caption: captionValue, label: "File")
        case let .collage(items, captionValue), let .slideshow(items, captionValue):
            return self.blocks(items, media: media, username: username) + caption(captionValue)
        case let .cover(inner):
            return self.blocks(of: inner, media: media, username: username)
        case let .map(latitude, longitude, _, _, captionValue):
            let coordinates = String(format: "%.6f, %.6f", latitude, longitude)
            let url = String(format: "https://maps.apple.com/?ll=%.6f,%.6f&q=%.6f,%.6f", latitude, longitude, latitude, longitude)
            let text = "📍 " + coordinates
            let start = ("📍 " as NSString).length
            return [.paragraph(FormattedText(text: text, entities: [TextEntity(range: start ..< (text as NSString).length, type: .textUrl(url: url))]))] + caption(captionValue)
        case let .webEmbed(url, _, _, captionValue, _, _, _):
            var result: [RichMarkdownBlock] = []
            if let url, !url.isEmpty {
                result.append(.paragraph(FormattedText(text: url)))
            }
            return result + caption(captionValue)
        case let .postEmbed(url, _, _, author, _, inner, captionValue):
            var result: [RichMarkdownBlock] = []
            if !author.isEmpty {
                result.append(.paragraph(FormattedText(text: author, entities: [TextEntity(range: 0 ..< (author as NSString).length, type: .bold)])))
            }
            result += self.blocks(inner, media: media, username: username)
            if !url.isEmpty {
                result.append(.paragraph(FormattedText(text: url)))
            }
            return [.quote(blocks: result, attribution: FormattedText(text: ""))] + caption(captionValue)
        case let .relatedArticles(title, articles):
            let items = articles.map { article -> RichMarkdownListItem in
                let label = article.title ?? article.url
                let text = FormattedText(text: label, entities: label == article.url ? [] : [TextEntity(range: 0 ..< (label as NSString).length, type: .textUrl(url: article.url))])
                return RichMarkdownListItem(blocks: [.paragraph(text)])
            }
            return [.paragraph(self.bold(inline(title))), .list(ordered: false, items: items)]
        case let .table(title, rows, _, _, _):
            let markdownRows = rows.map { row in
                row.cells.map { cell -> RichMarkdownTableCell in
                    let alignment: RichMarkdownTableCell.Alignment
                    switch cell.alignment {
                    case .left:
                        alignment = .left
                    case .center:
                        alignment = .center
                    case .right:
                        alignment = .right
                    }
                    return RichMarkdownTableCell(text: cell.text.map(inline) ?? FormattedText(text: ""), alignment: alignment, colspan: max(1, Int(cell.colspan)), rowspan: max(1, Int(cell.rowspan)))
                }
            }
            return [.paragraph(self.bold(inline(title))), .table(rows: markdownRows)]
        case let .details(title, inner, _):
            return [.paragraph(self.bold(inline(title)))] + self.blocks(inner, media: media, username: username)
        case let .buttonRow(_, buttons):
            var builder = InlineBuilder(username: username)
            for (index, button) in buttons.enumerated() {
                if index > 0 {
                    builder.append(.plain(" · "))
                }
                builder.append(.textButton(button))
            }
            return [.paragraph(builder.result)]
        }
    }

    private static func bold(_ text: FormattedText) -> FormattedText {
        let length = (text.text as NSString).length
        guard length > 0 else {
            return text
        }
        return FormattedText(text: text.text, entities: [TextEntity(range: 0 ..< length, type: .bold)] + text.entities)
    }

    // MARK: Inline

    public static func formatted(_ text: RichText, username: @escaping (PeerId) -> String?) -> FormattedText {
        var builder = InlineBuilder(username: username)
        builder.append(text)
        return builder.result
    }

    private struct InlineBuilder {
        let username: (PeerId) -> String?
        var text = ""
        var length = 0
        var entities: [TextEntity] = []

        init(username: @escaping (PeerId) -> String?) {
            self.username = username
        }

        var result: FormattedText {
            return FormattedText(text: self.text, entities: self.entities)
        }

        mutating func appendString(_ string: String) {
            self.text += string
            self.length += (string as NSString).length
        }

        mutating func wrap(_ inner: RichText, _ type: TextEntityType?) {
            let start = self.length
            self.append(inner)
            if let type, self.length > start {
                self.entities.append(TextEntity(range: start ..< self.length, type: type))
            }
        }

        mutating func append(_ richText: RichText) {
            switch richText {
            case .empty, .image:
                break
            case let .plain(string):
                self.appendString(string)
            case let .concat(parts):
                for part in parts {
                    self.append(part)
                }
            case let .bold(inner):
                self.wrap(inner, .bold)
            case let .italic(inner):
                self.wrap(inner, .italic)
            case let .strikethrough(inner):
                self.wrap(inner, .strikethrough)
            case let .fixed(inner):
                self.wrap(inner, .code)
            case let .url(inner, url, _):
                // A bare URL stays bare: Mattermost links it.
                let start = self.length
                self.append(inner)
                let covered = ((self.text as NSString).substring(from: start) as String)
                if !url.isEmpty && covered != url && self.length > start {
                    self.entities.append(TextEntity(range: start ..< self.length, type: .textUrl(url: url)))
                }
            case let .email(inner, email):
                let start = self.length
                self.append(inner)
                let covered = ((self.text as NSString).substring(from: start) as String)
                if !email.isEmpty && covered != email && self.length > start {
                    self.entities.append(TextEntity(range: start ..< self.length, type: .textUrl(url: "mailto:" + email)))
                }
            case let .formula(latex):
                // Inline LaTeX shows as code (readable, and `_`/`*` in it can't turn into emphasis).
                self.wrap(.plain(latex), .code)
            case let .textCustomEmoji(_, alt):
                self.appendString(alt)
            case let .textMentionName(inner, peerId):
                if let name = self.username(PeerId(peerId)), !name.isEmpty {
                    self.appendString("@" + name)
                } else {
                    self.append(inner)
                }
            case let .textButton(button):
                if case let .url(url) = button.action, !url.isEmpty {
                    self.wrap(button.text, .textUrl(url: url))
                } else {
                    self.append(button.text)
                }
            // No markdown for these: their text stays.
            case let .underline(inner), let .subscript(inner), let .superscript(inner), let .marked(inner),
                 let .phone(inner, _), let .anchor(inner, _), let .textAutoEmail(inner), let .textAutoPhone(inner),
                 let .textAutoUrl(inner), let .textBankCard(inner), let .textTonAddress(inner), let .textBotCommand(inner),
                 let .textCashtag(inner), let .textHashtag(inner), let .textMention(inner), let .textSpoiler(inner),
                 let .textDate(inner, _, _):
                self.append(inner)
            }
        }
    }
}
