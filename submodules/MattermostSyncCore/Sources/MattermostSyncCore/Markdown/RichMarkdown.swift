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
    /// Columns and rows the cell spans (at least 1). Markdown has no spans: the cell's content goes in its first column
    /// of its first row, and the other columns and rows it covers stay empty.
    public var colspan: Int
    public var rowspan: Int

    public init(text: FormattedText, alignment: Alignment = .left, colspan: Int = 1, rowspan: Int = 1) {
        self.text = text
        self.alignment = alignment
        self.colspan = colspan
        self.rowspan = rowspan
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
        var parts: [String] = []
        // Two lists of the same kind one after the other would merge into one: the second takes the other marker
        // (`-`/`*`, `1.`/`1)`).
        var previousList: (ordered: Bool, alternate: Bool)?
        for block in blocks {
            var alternate = false
            if case let .list(ordered, _) = block {
                if let previous = previousList, previous.ordered == ordered {
                    alternate = !previous.alternate
                }
            }
            guard let rendered = self.render(block, alternateListMarker: alternate) else {
                continue
            }
            parts.append(rendered)
            if case let .list(ordered, _) = block {
                previousList = (ordered, alternate)
            } else {
                previousList = nil
            }
        }
        return parts.joined(separator: separator)
    }

    private static func render(_ block: RichMarkdownBlock, alternateListMarker: Bool = false) -> String? {
        switch block {
        case let .paragraph(text):
            return nonEmpty(self.inline(text))
        case let .heading(level, text):
            guard let content = nonEmpty(self.inline(text, singleLine: true)) else {
                return nil
            }
            // A heading ending in ` #` would lose it as a closing sequence.
            var heading = content
            if let range = heading.range(of: "\\s#+$", options: .regularExpression) {
                let hashes = heading[range].drop(while: { $0 != "#" })
                heading.replaceSubrange(range, with: heading[range].prefix(while: { $0 != "#" }) + "\\" + hashes)
            }
            return String(repeating: "#", count: max(1, min(6, level))) + " " + heading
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
            return nonEmpty(self.list(ordered: ordered, items: items, alternateMarker: alternateListMarker))
        case let .table(rows):
            return self.table(rows)
        case let .formula(latex):
            return self.fenced(latex, language: "latex")
        case .divider:
            return "---"
        }
    }

    private static func list(ordered: Bool, items: [RichMarkdownListItem], alternateMarker: Bool) -> String {
        var lines: [String] = []
        for (index, item) in items.enumerated() {
            let marker = ordered ? "\(index + 1)\(alternateMarker ? ")" : ".") " : (alternateMarker ? "* " : "- ")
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
        typealias GridCell = (text: String, alignment: RichMarkdownTableCell.Alignment)
        // Spans become empty cells: a cell spanning columns leaves empty cells after it, and one spanning rows leaves
        // its columns empty in the rows below, so their cells keep their columns.
        var grid: [[GridCell]] = []
        var coveredRows: [Int: Int] = [:]
        for row in rows {
            var cells: [GridCell] = []
            var nextCovered: [Int: Int] = [:]
            func skipCovered() {
                while (coveredRows[cells.count] ?? 0) > 0 {
                    cells.append(("", .left))
                }
            }
            for cell in row {
                skipCovered()
                let column = cells.count
                let colspan = max(1, cell.colspan)
                let text = self.inline(cell.text, singleLine: true, escaping: true).replacingOccurrences(of: "|", with: "\\|")
                cells.append((text, cell.alignment))
                for _ in 1 ..< colspan {
                    cells.append(("", cell.alignment))
                }
                if cell.rowspan > 1 {
                    for covered in column ..< column + colspan {
                        nextCovered[covered] = cell.rowspan - 1
                    }
                }
            }
            skipCovered()
            // Rows the earlier spans still cover past this row's last cell stay empty there too.
            if let last = coveredRows.filter({ $0.value > 0 }).keys.max(), last >= cells.count {
                while cells.count <= last {
                    cells.append(("", .left))
                }
            }
            grid.append(cells)
            var remaining: [Int: Int] = [:]
            for (column, count) in coveredRows where count > 1 {
                remaining[column] = count - 1
            }
            for (column, count) in nextCovered {
                remaining[column] = max(remaining[column] ?? 0, count)
            }
            coveredRows = remaining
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
    /// turns line breaks into spaces, which keeps the UTF-16 length and so the entity ranges. A document's text is
    /// literal (`escaping`): markdown characters in it are escaped, so it shows as typed.
    private static func inline(_ text: FormattedText, singleLine: Bool = false, escaping: Bool = true) -> String {
        var formatted = text
        if singleLine {
            // Line and paragraph breaks become spaces, one per UTF-16 unit, so entity ranges stay valid (`\r\n` is one
            // Swift Character but two units).
            var scalars = String.UnicodeScalarView()
            for scalar in formatted.text.unicodeScalars {
                switch scalar {
                case "\n", "\r", "\u{2028}", "\u{2029}", "\u{0B}", "\u{0C}":
                    scalars.append(" ")
                default:
                    scalars.append(scalar)
                }
            }
            formatted.text = String(scalars)
        }
        var result = escaping ? MattermostMarkdown.markdown(fromLiteral: formatted) : MattermostMarkdown.markdown(from: formatted)
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        if singleLine {
            while let first = result.first, first.isWhitespace {
                result.removeFirst()
            }
        } else if escaping {
            result = self.lines(of: result).map(self.escapedLineStart).joined(separator: "\n")
        }
        return result
    }

    /// A line of literal text that would start a block: a heading (`#`), a quote (`>`), a list item (`-`, `+`,
    /// `1.`, `1)`), a setext underline or rule (`=`, `-`), or code (four spaces of indent). `*`, backticks and `~~`
    /// are escaped wherever they are (`MattermostMarkdown.markdown(fromLiteral:)`).
    static func escapedLineStart(_ line: String) -> String {
        let indent = line.prefix(while: { $0 == " " })
        var rest = Substring(line.dropFirst(indent.count))
        guard let first = rest.first else {
            return line
        }
        // Four spaces would make the line code: no-break spaces keep the indent without it.
        let leading = indent.count >= 4 ? String(repeating: "\u{00A0}", count: indent.count) : String(indent)
        if "#>-+=".contains(first) {
            return leading + "\\" + rest
        }
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        if !digits.isEmpty, digits.count <= 9 {
            rest = rest.dropFirst(digits.count)
            if let delimiter = rest.first, delimiter == "." || delimiter == ")", rest.dropFirst().first.map({ $0 == " " }) ?? true {
                return leading + digits + "\\" + rest
            }
            return leading + digits + rest
        }
        return leading + rest
    }

    private static func lines(of text: String) -> [String] {
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func nonEmpty(_ text: String) -> String? {
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
