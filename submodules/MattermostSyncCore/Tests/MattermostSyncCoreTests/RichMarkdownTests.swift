import Foundation
import XCTest
@testable import MattermostSyncCore

/// Rich messages (Telegram's composer documents) → Mattermost markdown (`RichMarkdown`), and block quotes on the
/// plain-text path (`MattermostMarkdown.markdown(from:)`).
final class RichMarkdownTests: XCTestCase {
    private func text(_ string: String, _ entities: [(String, TextEntityType)] = []) -> FormattedText {
        let ns = string as NSString
        return FormattedText(text: string, entities: entities.map { substring, type in
            let range = ns.range(of: substring)
            return TextEntity(range: range.location ..< (range.location + range.length), type: type)
        })
    }

    func testParagraphsAndHeadings() {
        let blocks: [RichMarkdownBlock] = [
            .heading(level: 1, text: text("Release notes")),
            .paragraph(text("Ship it today", [("it", .bold)])),
            .paragraph(text("")),
            .heading(level: 2, text: text("Bold heading", [("Bold", .bold)])),
            .paragraph(text("A link and code", [("link", .textUrl(url: "https://example.com")), ("code", .code)])),
            .heading(level: 9, text: text("deep\nheading")),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        # Release notes

        Ship **it** today

        ## **Bold** heading

        A [link](https://example.com) and `code`

        ###### deep heading
        """)
    }

    func testInlineFormatting() {
        let blocks: [RichMarkdownBlock] = [
            .paragraph(text("bold italic struck", [("bold", .bold), ("italic", .italic), ("struck", .strikethrough)])),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), "**bold** _italic_ ~~struck~~")
    }

    func testCodeBlockAndFormula() {
        let blocks: [RichMarkdownBlock] = [
            .code(text: "let x = 1\nprint(x)\n", language: "swift"),
            .code(text: "has ``` fence", language: nil),
            .code(text: "  \n", language: "swift"),
            .formula(latex: "E = mc^2"),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        ```swift
        let x = 1
        print(x)
        ```

        ````
        has ``` fence
        ````

        ```latex
        E = mc^2
        ```
        """)
    }

    func testLists() {
        let nested = RichMarkdownBlock.list(ordered: true, items: [
            RichMarkdownListItem(blocks: [.paragraph(text("first sub"))]),
            RichMarkdownListItem(blocks: [.paragraph(text("second sub"))]),
        ])
        let blocks: [RichMarkdownBlock] = [
            .list(ordered: false, items: [
                RichMarkdownListItem(blocks: [.paragraph(text("apples", [("apples", .bold)]))]),
                RichMarkdownListItem(blocks: [.paragraph(text("pears")), nested]),
                RichMarkdownListItem(blocks: [.paragraph(text("two\nlines"))]),
            ]),
            .list(ordered: true, items: [
                RichMarkdownListItem(blocks: [.paragraph(text("one"))]),
                RichMarkdownListItem(blocks: [.paragraph(text("two"))]),
            ]),
            .list(ordered: false, items: [
                RichMarkdownListItem(blocks: [.paragraph(text("done"))], checked: true),
                RichMarkdownListItem(blocks: [.paragraph(text("todo"))], checked: false),
                RichMarkdownListItem(blocks: [], checked: false),
            ]),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        - **apples**
        - pears
          1. first sub
          2. second sub
        - two
          lines

        1. one
        2. two

        - [x] done
        - [ ] todo
        - [ ]
        """)
    }

    func testTables() {
        let blocks: [RichMarkdownBlock] = [
            .table(rows: [
                [RichMarkdownTableCell(text: text("Name")), RichMarkdownTableCell(text: text("Qty"), alignment: .right), RichMarkdownTableCell(text: text("Note"), alignment: .center)],
                [RichMarkdownTableCell(text: text("a|b", [("a|b", .code)])), RichMarkdownTableCell(text: text("2")), RichMarkdownTableCell(text: text("multi\nline", [("multi", .bold)]))],
                [RichMarkdownTableCell(text: text("spans two"), colspan: 2)],
            ]),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        | Name | Qty | Note |
        | --- | ---: | :---: |
        | `a\\|b` | 2 | **multi** line |
        | spans two |  |  |
        """)
    }

    func testQuotesAndDivider() {
        let blocks: [RichMarkdownBlock] = [
            .quote(blocks: [
                .paragraph(text("quoted text", [("text", .bold)])),
                .quote(blocks: [.paragraph(text("nested"))], attribution: text("")),
                .list(ordered: false, items: [RichMarkdownListItem(blocks: [.paragraph(text("item"))])]),
            ], attribution: text("Ada", [("Ada", .bold)])),
            .divider,
            .quote(blocks: [.paragraph(text(""))], attribution: text("")),
            .paragraph(text("after")),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        > quoted **text**
        >
        > > nested
        >
        > - item
        >
        > — **Ada**

        ---

        after
        """)
    }

    func testEmptyDocumentIsEmpty() {
        XCTAssertEqual(RichMarkdown.markdown(from: []), "")
        XCTAssertEqual(RichMarkdown.markdown(from: [.paragraph(text("  ")), .table(rows: [])]), "")
    }

    // MARK: Plain-text path: block quotes

    func testBlockQuoteEntities() {
        let cases: [(FormattedText, String, UInt)] = [
            (text("quoted words", [("quoted words", .blockQuote)]), "> quoted words", #line),
            (text("intro\nquoted\nlines\nafter", [("quoted\nlines", .blockQuote), ("quoted", .bold)]), "intro\n> **quoted**\n> lines\n\nafter", #line),
            (text("intro\nquoted\n", [("quoted\n", .blockQuote)]), "intro\n> quoted", #line),
            (text("first\nsecond", [("first", .blockQuote), ("second", .blockQuote)]), "> first\n\n> second", #line),
            (text("intro quoted", [("quoted", .blockQuote)]), "intro \n> quoted", #line),
            (text("q\nlet x = 1", [("q\nlet x = 1", .blockQuote), ("let x = 1", .pre(language: "swift"))]), "> q\n> ```swift\n> let x = 1\n> ```", #line),
        ]
        for (formatted, markdown, line) in cases {
            XCTAssertEqual(MattermostMarkdown.markdown(from: formatted), markdown, line: line)
        }
    }

    func testBlockQuoteRoundTripsThroughParser() {
        let formatted = text("intro\nquoted text\nafter", [("quoted text", .blockQuote), ("text", .italic)])
        let markdown = MattermostMarkdown.markdown(from: formatted)
        let parsed = MattermostMarkdown.parse(markdown)
        XCTAssertTrue(parsed.text.contains("quoted text"))
        XCTAssertTrue(parsed.entities.contains(where: { $0.type == .blockQuote && parsed.substring(for: $0) == "quoted text" }), "\(markdown.debugDescription) → \(parsed)")
        XCTAssertFalse(parsed.entities.contains(where: { $0.type == .blockQuote && parsed.substring(for: $0).contains("after") }), "\(parsed)")
    }
    // MARK: Captions made from a composer document

    func testCaptionDocumentMarkdown() {
        // What the composer's document becomes as a photo caption: a heading, a list and bold text.
        let blocks: [RichMarkdownBlock] = [
            .heading(level: 2, text: text("Trip photos")),
            .list(ordered: false, items: [
                RichMarkdownListItem(blocks: [.paragraph(text("day one"))]),
                RichMarkdownListItem(blocks: [.paragraph(text("day two"))]),
            ]),
            .paragraph(text("Best one is this", [("this", .bold)])),
            .paragraph(text("Best of all", [("all", .bold)])),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        ## Trip photos

        - day one
        - day two

        Best one is **this**

        Best of **all**
        """)
    }

    func testCaptionMatchesDocument() {
        let document = "Trip photos\nday one\nday two\nBest of all"
        let cases: [(String, Bool, UInt)] = [
            ("Trip photos\nday one\nday two\nBest of all", true, #line),
            // Layout differences between the caption field and the composer don't count.
            ("  Trip photos\n\nday one\r\nday two  \nBest of all\n", true, #line),
            ("Trip photos\u{2028}day one\nday two\nBest of all", true, #line),
            // An edit in the media picker does: the caption goes as typed.
            ("Trip photos\nday one\nday two\nBest of all!", false, #line),
            ("Trip photos\nday one\nBest of all", false, #line),
            ("Trip photos day one day two Best of all", false, #line),
            ("", false, #line),
        ]
        for (caption, expected, line) in cases {
            XCTAssertEqual(RichCaption.captionMatchesDocument(caption: caption, documentText: document), expected, line: line)
        }
        XCTAssertFalse(RichCaption.captionMatchesDocument(caption: "  \n", documentText: "\n"))
    }
    // MARK: Review fixes

    func testRowspanKeepsColumns() {
        // C spans two rows: B (second row) stays under A.
        let blocks: [RichMarkdownBlock] = [
            .table(rows: [
                [RichMarkdownTableCell(text: text("C"), rowspan: 2), RichMarkdownTableCell(text: text("A"))],
                [RichMarkdownTableCell(text: text("B"))],
            ]),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        | C | A |
        | --- | --- |
        |  | B |
        """)
        // A 2×2 block in the middle, and a span running past the last row's cells.
        let wide: [RichMarkdownBlock] = [
            .table(rows: [
                [RichMarkdownTableCell(text: text("a")), RichMarkdownTableCell(text: text("big"), colspan: 2, rowspan: 2), RichMarkdownTableCell(text: text("d"))],
                [RichMarkdownTableCell(text: text("e")), RichMarkdownTableCell(text: text("f"))],
                [RichMarkdownTableCell(text: text("g")), RichMarkdownTableCell(text: text("h")), RichMarkdownTableCell(text: text("i")), RichMarkdownTableCell(text: text("j"), rowspan: 2)],
                [RichMarkdownTableCell(text: text("k"))],
            ]),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: wide), """
        | a | big |  | d |
        | --- | --- | --- | --- |
        | e |  |  | f |
        | g | h | i | j |
        | k |  |  |  |
        """)
    }

    func testLiteralTextIsEscaped() {
        let blocks: [RichMarkdownBlock] = [
            .paragraph(text("# not a heading\n> not a quote\n1. not a list\n2) nor this\n- nor this\n+ nor this\n=== no underline\n    not code")),
            .paragraph(text("a *star*, _under_ and ~~tilde~~, [brackets], `ticks` and back\\slash")),
            .paragraph(text("snake_case @john_doe ~town-square stay as they are")),
            .paragraph(text("bold *inside*", [("*inside*", .bold)])),
            .paragraph(text("code *stays*", [("*stays*", .code)])),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        \\# not a heading
        \\> not a quote
        1\\. not a list
        2\\) nor this
        \\- nor this
        \\+ nor this
        \\=== no underline
        \u{00A0}\u{00A0}\u{00A0}\u{00A0}not code

        a \\*star\\*, \\_under\\_ and \\~\\~tilde\\~\\~, \\[brackets\\], \\`ticks\\` and back\\\\slash

        snake_case @john_doe ~town-square stay as they are

        bold **\\*inside\\***

        code `*stays*`
        """)
        // Escaped text reads back as the same text.
        let literal = "1. a *b* _c_ [d] ~~e~~ \\f"
        let parsed = MattermostMarkdown.parse(RichMarkdown.markdown(from: [.paragraph(text(literal))]))
        XCTAssertEqual(parsed.text, literal)
        XCTAssertTrue(parsed.entities.isEmpty, "\(parsed)")
    }

    func testHeadingTrailingHashAndTableBackslash() {
        let blocks: [RichMarkdownBlock] = [
            .heading(level: 2, text: text("Learn C #")),
            .heading(level: 2, text: text("C# stays")),
            .table(rows: [[RichMarkdownTableCell(text: text("a\\|b"))]]),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        ## Learn C \\#

        ## C# stays

        | a\\\\\\|b |
        | --- |
        """)
        XCTAssertEqual(MattermostMarkdown.parse("## Learn C \\#").text, "Learn C #")
    }

    func testAdjacentListsAlternateMarkers() {
        func list(_ ordered: Bool, _ items: String...) -> RichMarkdownBlock {
            return .list(ordered: ordered, items: items.map { RichMarkdownListItem(blocks: [.paragraph(text($0))]) })
        }
        let blocks: [RichMarkdownBlock] = [list(false, "a"), list(false, "b"), list(false, "c"), list(true, "one"), list(true, "two"), .paragraph(text("p")), list(false, "d")]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        - a

        * b

        - c

        1. one

        1) two

        p

        - d
        """)
    }

    func testRichEditSourceDetectsBlockStructure() {
        let structured = ["## Title", "# x", "- item", "* item", "+ item", "1. one", "3) three", "> quote", "| a | b |", "```swift\nx\n```", "~~~\nx\n~~~", "Title\n===", "text\n---", "para\n\n- list"]
        for markdown in structured {
            XCTAssertTrue(RichEditSource.hasBlockStructure(markdown), markdown)
        }
        let flat = ["plain **bold** _it_ `code`", "#hashtag and ~channel", "-5 degrees", "1.5 litres", "a - b", "    ", "", "####### seven", "[link](https://x.com)"]
        for markdown in flat {
            XCTAssertFalse(RichEditSource.hasBlockStructure(markdown), markdown)
        }
    }
    func testCellLinesAreJoinedWithSpaces() {
        // A merged cell's lines (however the break is spelled) read as words with spaces between, and the
        // formatting after a two-unit `\r\n` stays on its words.
        let blocks: [RichMarkdownBlock] = [
            .table(rows: [
                [RichMarkdownTableCell(text: text("mugs\nteapots")), RichMarkdownTableCell(text: text("a\u{2028}b\u{2029}c"))],
                [RichMarkdownTableCell(text: text("one\r\ntwo", [("two", .bold)])), RichMarkdownTableCell(text: text("x"))],
            ]),
            .heading(level: 3, text: text("Head\r\nline", [("line", .italic)])),
        ]
        XCTAssertEqual(RichMarkdown.markdown(from: blocks), """
        | mugs teapots | a b c |
        | --- | --- |
        | one  **two** | x |

        ### Head  _line_
        """)
    }
}
