import Foundation

/// A photo or file caption made from a composer document (headings, lists, quotes, tables): the caption field holds the
/// document's plain text, and Relay sends the document's markdown instead (`RelayRichCaptionMessageAttribute`) as long
/// as the caption is still that text.
public enum RichCaption {
    /// Whether `caption` is still the plain text of the document it was made from (`documentText`), so the document can
    /// stand for it. Spaces around lines, line-break characters and blank lines between paragraphs don't count (the caption
    /// field and the composer may lay paragraphs out differently); any other edit in the media picker does, and the
    /// caption then goes as typed.
    public static func captionMatchesDocument(caption: String, documentText: String) -> Bool {
        let caption = self.normalized(caption)
        return !caption.isEmpty && caption == self.normalized(documentText)
    }

    static func normalized(_ text: String) -> String {
        var lines: [Substring] = []
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            var end = trimmed.endIndex
            while end > trimmed.startIndex, let last = trimmed[..<end].last, last == " " || last == "\t" {
                end = trimmed.index(before: end)
            }
            let content = trimmed[..<end]
            if !content.isEmpty {
                lines.append(content)
            }
        }
        return lines.joined(separator: "\n")
    }
}
