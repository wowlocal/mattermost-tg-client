import Foundation
import Testing
@testable import RelayHomeWidgetKit

/// The server's shared vectors (infra/relay-browser/hub/home-vectors.json): every case the server accepts draws the
/// same one-line text here (and in Android's `relay-agent`).
@Suite struct VectorsTests {
    struct Case {
        let name: String
        let template: String
        let fields: String
        let accepted: Bool
        let line: String?
    }

    static func cases() throws -> [Case] {
        let url = try #require(Bundle.module.url(forResource: "home-vectors", withExtension: "json"))
        let list = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return try list.map { raw in
            let fields = try JSONSerialization.data(withJSONObject: raw["fields"] ?? [:], options: [.fragmentsAllowed])
            return Case(name: raw["name"] as? String ?? "", template: raw["template"] as? String ?? "", fields: String(decoding: fields, as: UTF8.self), accepted: raw["accepted"] as? Bool ?? false, line: raw["line"] as? String)
        }
    }

    @Test func acceptedLinesMatch() throws {
        let cases = try Self.cases()
        #expect(cases.count > 50)
        var checked = 0
        for item in cases where item.accepted {
            guard let line = item.line else {
                continue
            }
            let content = RelayHomeContent.make(title: "T", template: item.template, fields: item.fields, visual: nil, home: true)
            #expect(content.line == line, "\(item.name): \(content.line) != \(line)")
            checked += 1
        }
        #expect(checked > 40)
    }
}
