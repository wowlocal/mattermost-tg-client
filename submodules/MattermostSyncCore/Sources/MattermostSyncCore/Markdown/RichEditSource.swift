import Foundation

/// Own posts whose markdown has block structure keep it (`RelayMarkdownSourceMessageAttribute`), so an edit starts from
/// the markdown as a rich document rather than from the rendered text, which can't carry the structure.
public enum RichEditSource {
    /// A heading, a list item, a quote, a table row, a code fence or a setext underline on some line.
    public static func hasBlockStructure(_ markdown: String) -> Bool {
        for rawLine in markdown.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.drop(while: { $0 == " " })
            guard let first = line.first, rawLine.count - line.count < 4 else {
                continue
            }
            switch first {
            case "#":
                let hashes = line.prefix(while: { $0 == "#" })
                if hashes.count <= 6, line.dropFirst(hashes.count).first.map({ $0 == " " }) ?? true {
                    return true
                }
            case "-", "*", "+":
                if line.dropFirst().first == " " {
                    return true
                }
                if first != "+", line.allSatisfy({ $0 == first || $0 == " " }), line.filter({ $0 == first }).count >= 3 {
                    return true
                }
            case ">", "|":
                return true
            case "`", "~":
                if line.hasPrefix(String(repeating: first, count: 3)) {
                    return true
                }
            case "=":
                if line.allSatisfy({ $0 == "=" || $0 == " " }) {
                    return true
                }
            default:
                let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
                if !digits.isEmpty, digits.count <= 9 {
                    let rest = line.dropFirst(digits.count)
                    if let delimiter = rest.first, delimiter == "." || delimiter == ")", rest.dropFirst().first == " " {
                        return true
                    }
                }
            }
        }
        return false
    }
}
