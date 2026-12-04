import Foundation

/// A rich message (Telegram's composer documents: headings, lists, tables, quotes, code blocks, formulas, …) in the
/// shape Mattermost markdown can carry. MattermostSync maps a message's `InstantPage` onto these blocks
/// (`OutgoingRichText`); `RichMarkdown.markdown(from:)` writes them. Inline text is `FormattedText`, serialized by
/// `MattermostMarkdown.markdown(from:)` (bold, italic, strikethrough, code, links).
public indirect enum RichMarkdownBlock: Hashable, Sendable {
    case paragraph(FormattedText)
    /// Level 1–6 (`#` … `######`).
    case heading(level: Int, text: FormattedText)
    case code(text: String, language: String?)
    /// `>` lines; a non-empty attribution follows the content as `— author`.
    case quote(blocks: [RichMarkdownBlock], attribution: FormattedText)
    case list(ordered: Bool, items: [RichMarkdownListItem])
    /// A GitHub-style pipe table. The first row is the header (markdown tables always have one).
    case table(rows: [[RichMarkdownTableCell]])
    /// A display formula: a `latex` code block, which Mattermost renders when LaTeX is enabled and shows as code
    /// otherwise.
    case formula(latex: String)
    case divider
}

public struct RichMarkdownListItem: Hashable, Sendable {
    public var blocks: [RichMarkdownBlock]
    /// nil: not a task; false: `[ ]`; true: `[x]`.
    public var checked: Bool?

    public init(blocks: [RichMarkdownBlock], checked: Bool? = nil) {
        self.blocks = blocks
        self.checked = checked
    }
}

public struct RichMarkdownTableCell: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable {
        case left
        case center
        case right
    }

    public var text: FormattedText
    public var alignment: Alignment
    /// Columns the cell spans (at least 1). Markdown has no spans: the cell's content goes in the first column and
    /// the others stay empty.
    public var colspan: Int

    public init(text: FormattedText, alignment: Alignment = .left, colspan: Int = 1) {
        self.text = text
        self.alignment = alignment
        self.colspan = colspan
    }
}

public enum RichMarkdown {
    /// Mattermost markdown for a rich message: blocks separated by blank lines. Empty blocks (blank paragraphs the
    /// editor keeps for spacing) are left out. Inline text passes through unescaped, as on the plain-text path
    /// (`MattermostMarkdown.markdown(from:)`), because Mattermost users type markdown directly.
    public static func markdown(from blocks: [RichMarkdownBlock]) -> String {
        return self.render(blocks, separator: "\n\n")
    }

    // MARK: Blocks

    private static func render(_ blocks: [RichMarkdownBlock], separator: String) -> String {
        return blocks.compactMap { self.render($0) }.joined(separator: separator)
    }

    private static func render(_ block: RichMarkdownBlock) -> String? {
        switch block {
        case let .paragraph(text):
            return nonEmpty(self.inline(text))
        case let .heading(level, text):
            guard let content = nonEmpty(self.inline(text, singleLine: true)) else {
                return nil
            }
            return String(repeating: "#", count: max(1, min(6, level))) + " " + content
        case let .code(text, language):
            return self.fenced(text, language: language)
        case let .quote(blocks, attribution):
            var content = self.render(blocks, separator: "\n\n")
            if let author = nonEmpty(self.inline(attribution, singleLine: true)) {
                content += (content.isEmpty ? "" : "\n\n") + "— " + author
            }
            guard !content.isEmpty else {
                return nil
            }
            return self.lines(of: content).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        case let .list(ordered, items):
            return nonEmpty(self.list(ordered: ordered, items: items))
        case let .table(rows):
            return self.table(rows)
        case let .formula(latex):
            return self.fenced(latex, language: "latex")
        case .divider:
            return "---"
        }
    }

    private static func list(ordered: Bool, items: [RichMarkdownListItem]) -> String {
        var lines: [String] = []
        for (index, item) in items.enumerated() {
            let marker = ordered ? "\(index + 1). " : "- "
            let task: String
            switch item.checked {
            case .none:
                task = ""
            case .some(false):
                task = "[ ] "
            case .some(true):
                task = "[x] "
            }
            // Tight list: an item's blocks (its text, then a nested list) follow each other line by line.
            let content = self.render(item.blocks, separator: "\n")
            let indent = String(repeating: " ", count: marker.count)
            let contentLines = content.isEmpty ? [""] : self.lines(of: content)
            for (lineIndex, line) in contentLines.enumerated() {
                if lineIndex == 0 {
                    let first = marker + task + line
                    lines.append(String(first.reversed().drop(while: { $0 == " " }).reversed()))
                } else {
                    lines.append(line.isEmpty ? "" : indent + line)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func table(_ rows: [[RichMarkdownTableCell]]) -> String? {
        // Spans become empty cells, so every row has as many columns as the widest one.
        var grid: [[(text: String, alignment: RichMarkdownTableCell.Alignment)]] = rows.map { row in
            row.flatMap { cell -> [(text: String, alignment: RichMarkdownTableCell.Alignment)] in
                let text = self.inline(cell.text, singleLine: true).replacingOccurrences(of: "|", with: "\\|")
                return [(text, cell.alignment)] + Array(repeating: ("", cell.alignment), count: max(0, cell.colspan - 1))
            }
        }
        let columns = grid.map { $0.count }.max() ?? 0
        guard columns > 0 else {
            return nil
        }
        for index in grid.indices where grid[index].count < columns {
            grid[index] += Array(repeating: ("", .left), count: columns - grid[index].count)
        }
        func row(_ cells: [String]) -> String {
            return "| " + cells.joined(separator: " | ") + " |"
        }
        let header = grid[0]
        let delimiter = header.map { cell -> String in
            switch cell.alignment {
            case .left:
                return "---"
            case .center:
                return ":---:"
            case .right:
                return "---:"
            }
        }
        var lines = [row(header.map { $0.text }), row(delimiter)]
        for cells in grid.dropFirst() {
            lines.append(row(cells.map { $0.text }))
        }
        return lines.joined(separator: "\n")
    }

    private static func fenced(_ text: String, language: String?) -> String? {
        var content = text
        while content.hasSuffix("\n") {
            content.removeLast()
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        var longest = 0
        var current = 0
        for character in content {
            if character == "`" {
                current += 1
                longest = max(longest, current)
            } else {
                current = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        // The info string ends at whitespace and can't hold a backtick.
        let info = (language ?? "").filter { !$0.isWhitespace && $0 != "`" }
        return fence + info + "\n" + content + "\n" + fence
    }

    // MARK: Inline

    /// Inline markdown of `text`, without trailing whitespace. `singleLine` (headings, table cells, attributions)
    /// turns line breaks into spaces, which keeps the UTF-16 length and so the entity ranges.
    private static func inline(_ text: FormattedText, singleLine: Bool = false) -> String {
        var formatted = text
        if singleLine {
            formatted.text = String(formatted.text.map { $0 == "\n" || $0 == "\r" ? " " : $0 })
        }
        var result = MattermostMarkdown.markdown(from: formatted)
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        if singleLine {
            while let first = result.first, first.isWhitespace {
                result.removeFirst()
            }
        }
        return result
    }

    private static func lines(of text: String) -> [String] {
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func nonEmpty(_ text: String) -> String? {
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
