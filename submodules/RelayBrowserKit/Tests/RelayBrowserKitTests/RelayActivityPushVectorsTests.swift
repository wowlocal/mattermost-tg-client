import Foundation
import Testing
@testable import RelayBrowserKit

/// The server's Live Activity pushes (docs/relay-live-activity.md, phase B): the plugin (org.relaychat.browser,
/// infra/relay-browser/server/liveactivity_content.go) builds the content in Go and pushes it as `content-state`;
/// these vectors are what its tests pushed (its testdata keeps a byte-identical copy). The system decodes a push with
/// a plain `JSONDecoder`, so the content must decode that way, keep every key, and say what the server meant.
struct RelayActivityPushVectorsTests {
    struct Alert: Decodable {
        var title: String
        var body: String
    }

    struct Vector: Decodable {
        var name: String
        var content: RelayActivityContent
        var lock: String
        var island: String
        var alert: Alert?
        var event: String
        var priority: Int
    }

    private func load() throws -> (vectors: [Vector], raw: [[String: Any]]) {
        let url = try #require(Bundle.module.url(forResource: "activity_push_vectors", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let vectors = try JSONDecoder().decode([Vector].self, from: data)
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return (vectors, raw)
    }

    @Test func theServersContentReadsAsMeant() throws {
        let (vectors, _) = try load()
        #expect(vectors.count >= 6)
        for vector in vectors {
            #expect(vector.content.debugText(lockScreen: true) == vector.lock, "\(vector.name)")
            #expect(vector.content.debugText(lockScreen: false) == vector.island, "\(vector.name)")
            // The lock screen's generic tier never carries the request, the title or the site.
            let lock = vector.content.debugText(lockScreen: true)
            if !vector.content.message.isEmpty {
                #expect(!lock.contains(vector.content.message), "\(vector.name)")
            }
            #expect(!lock.contains(vector.content.site), "\(vector.name)")
        }
    }

    /// Go's struct and Swift's Codable agree key for key: decoding and encoding again gives the same JSON, and the
    /// server's texts are already within Swift's byte budgets (the initializer would cut them otherwise).
    @Test func sameKeysBothWays() throws {
        let (vectors, raw) = try load()
        for (vector, object) in zip(vectors, raw) {
            let pushed = try #require(object["content"] as? [String: Any])
            let again = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(vector.content)) as? [String: Any])
            #expect(Set(pushed.keys) == Set(again.keys), "\(vector.name)")
            #expect(pushed.keys.count == 19, "\(vector.name)")
            #expect(NSDictionary(dictionary: pushed).isEqual(to: again), "\(vector.name)")
            #expect(vector.content.message.utf8.count <= RelayActivityContent.Limit.message, "\(vector.name)")
        }
    }

    /// The alert is the generic one the app makes itself (decision 8): «Виталику нужны вы», «Откройте Relay».
    @Test func theAlertIsTheAppsOwn() throws {
        let (vectors, _) = try load()
        for vector in vectors {
            let strings = vector.content.strings
            if let alert = vector.alert {
                #expect(vector.content.wantsPerson, "\(vector.name)")
                #expect(alert.title == strings.activityNeedsYou(vector.content.bot), "\(vector.name)")
                #expect(alert.body == strings.activityOpenRelay, "\(vector.name)")
                #expect(vector.priority == 10, "\(vector.name)")
            }
            if vector.content.state == .done {
                #expect(vector.event == "end" && vector.priority == 10, "\(vector.name)")
            }
            if vector.content.state == .working {
                #expect(vector.priority == 5 && vector.alert == nil, "\(vector.name)")
            }
        }
        let long = try #require(vectors.first { $0.name == "needs-long" })
        #expect(long.content.message.hasSuffix("…"))
        #expect(RelayActivityContent.truncate(long.content.message, bytes: RelayActivityContent.Limit.message) == long.content.message)
    }
}
