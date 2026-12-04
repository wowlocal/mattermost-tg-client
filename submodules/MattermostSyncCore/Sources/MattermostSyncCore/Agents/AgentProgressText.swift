import Foundation

/// What a bot's post in an agent turn is (docs/relay-thread-follow.md, "Turns").
///
/// Hermes posts its tool progress as one post it edits as tools run (`gateway/run_turn_progress.py`, the
/// `gateway.progress.*` and `display.verb.*` lines): "📖 client_browser_page_text...", "🐍 Running code import re…",
/// "💻 terminal" before a code block. Such a post shows the bot is still working; it is not the answer. The voice
/// transcript echo ("🎙️ \"…\"") is not an answer either. This is a port of `is_status_post` in
/// `tools/hermes-relay-browser/relay_browser/thread_context.py`; keep the two in step.
public enum AgentPostKind: Equatable, Sendable {
    /// Every line is a Hermes progress line (a code block after a tool header counts with it).
    case progress
    /// The gateway's transcript of the person's voice message.
    case transcript
    /// Anything else: an answer, a question, an approval card.
    case answer
}

public enum AgentProgressText {
    static let transcriptMark: Unicode.Scalar = "\u{1F399}"

    /// `display.verb.*` (English: the gateway's locale is English for every profile here).
    static let verbs = ["Searching the web", "Reading skill", "Listing skills", "Updating skill", "Searching past sessions",
                        "Searching files", "Running code", "Generating image", "Generating video", "Generating speech",
                        "Looking at the image", "Updating memory", "Updating tasks", "Delegating", "Scheduling", "Browsing",
                        "Clicking", "Typing", "Reading", "Writing", "Editing", "Running", "Asking"]

    private static let tool = "[a-z][a-z0-9]*(?:_[a-z0-9]+)*"
    private static let repeatCount = "(?:\\s*\\(×\\d+\\))?"
    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants: a failure is a programming error caught by the tests.
        return try! NSRegularExpression(pattern: pattern, options: [])
    }
    private static let progressPatterns: [NSRegularExpression] = [
        regex("^\(tool)(?:\\.\\.\\.|…)\(repeatCount)$"),      // tool_pending
        regex("^\(tool): [\"“].*\(repeatCount)$"),             // tool_preview
        regex("^\(tool)\\(\\[.*$"),                            // tool_verbose
    ]
    private static let toolWithUnderscore = regex("^[a-z][a-z0-9]*(?:_[a-z0-9]+)+\(repeatCount)$")
    private static let bareTool = regex("^\(tool)\(repeatCount)$")
    private static let verboseHead = regex("^\(tool)\\(\\[")
    private static let summary = regex("^Self-improvement review:")

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        return regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The length (in unicode scalars) of the emoji prefix of a line: symbols, variation selectors, joiners, skin
    /// tones. 0 when the line starts otherwise.
    static func leadingSymbolCount(_ line: Substring) -> Int {
        var count = 0
        for scalar in line.unicodeScalars {
            let value = scalar.value
            if value == 0xFE0F || value == 0xFE0E || value == 0x200D || (0x1F3FB ... 0x1F3FF).contains(value) {
                count += 1
                continue
            }
            let category = scalar.properties.generalCategory
            if category == .otherSymbol || category == .modifierSymbol || (0x1F000 ... 0x1FAFF).contains(value) || (0x2600 ... 0x27BF).contains(value) {
                count += 1
                continue
            }
            break
        }
        return count
    }

    /// The line after its emoji prefix, and whether it had one followed by whitespace.
    private static func afterSymbol(_ line: String) -> (rest: String, hasSymbol: Bool, symbolCount: Int) {
        let n = leadingSymbolCount(Substring(line))
        let scalars = line.unicodeScalars
        let index = scalars.index(scalars.startIndex, offsetBy: n)
        let tail = String(scalars[index...])
        let spaced = tail.first.map { $0.isWhitespace } ?? false
        return (tail.trimmingCharacters(in: .whitespacesAndNewlines), n > 0 && spaced, n)
    }

    static func isProgressLine(_ line: String) -> Bool {
        let (rest, hasSymbol, _) = afterSymbol(line)
        guard hasSymbol, !rest.isEmpty else {
            return false
        }
        if progressPatterns.contains(where: { matches($0, rest) }) || matches(toolWithUnderscore, rest) || matches(summary, rest) {
            return true
        }
        return verbs.contains(where: { rest == $0 || rest.hasPrefix($0 + " ") })
    }

    /// The kind of a bot post by its text.
    public static func kind(of text: String) -> AgentPostKind {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else {
            return .answer
        }
        if first.unicodeScalars.first == transcriptMark {
            return .transcript
        }
        let (firstRest, _, firstSymbols) = afterSymbol(first)
        if firstSymbols > 0, matches(verboseHead, firstRest) {
            return .progress  // tool_verbose: "{emoji} {tool}({keys})" and the arguments below it
        }
        let hasCode = text.contains("```")
        var inCode = false
        for line in lines {
            if line.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                continue
            }
            let (rest, _, symbols) = afterSymbol(line)
            // tool_head before a code block ("💻 terminal" + ```cmd```): a bare identifier is a tool name there.
            if symbols > 0, hasCode, matches(bareTool, rest) {
                continue
            }
            if !isProgressLine(line) {
                return .answer
            }
        }
        return .progress
    }
}
