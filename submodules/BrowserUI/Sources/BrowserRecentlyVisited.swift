import Foundation
import TelegramCore
import SwiftSignalKit
import TelegramUIPreferences

private struct RecentlyVisitedLinkItemId {
    public let rawValue: EngineMemoryBuffer
    
    var value: String {
        return String(data: self.rawValue.makeData(), encoding: .utf8) ?? ""
    }
    
    init(_ rawValue: EngineMemoryBuffer) {
        self.rawValue = rawValue
    }
    
    init?(_ value: String) {
        if let data = value.data(using: .utf8) {
            self.rawValue = EngineMemoryBuffer(data: data)
        } else {
            return nil
        }
    }
}

public final class RecentVisitedLinkItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case webPage
    }
    
    public let webPage: TelegramMediaWebpage
    
    public init(webPage: TelegramMediaWebpage) {
        self.webPage = webPage
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let webPageData = try container.decodeIfPresent(Data.self, forKey: .webPage) {
            self.webPage = EnginePostboxDecoder(buffer: EngineMemoryBuffer(data: webPageData)).decodeRootObject() as! TelegramMediaWebpage
        } else {
            fatalError()
        }
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        let encoder = EnginePostboxEncoder()
        encoder.encodeRootObject(self.webPage)
        let webPageData = encoder.makeData()
        try container.encode(webPageData, forKey: .webPage)
    }
}

func addRecentlyVisitedLink(engine: TelegramEngine, webPage: TelegramMediaWebpage) -> Signal<Never, NoError> {
    if let url = webPage.content.url, let itemId = RecentlyVisitedLinkItemId(url) {
        return engine.orderedLists.addOrMoveToFirstPosition(collectionId: ApplicationSpecificOrderedItemListCollectionId.browserRecentlyVisited, id: itemId.rawValue, item: RecentVisitedLinkItem(webPage: webPage), removeTailIfCountExceeds: 10)
    } else {
        return .complete()
    }
}

func removeRecentlyVisitedLink(engine: TelegramEngine, url: String) -> Signal<Never, NoError> {
    if let itemId = RecentlyVisitedLinkItemId(url) {
        return engine.orderedLists.removeItem(collectionId: ApplicationSpecificOrderedItemListCollectionId.browserRecentlyVisited, id: itemId.rawValue)
    } else {
        return .complete()
    }
}

func clearRecentlyVisitedLinks(engine: TelegramEngine) -> Signal<Never, NoError> {
    return engine.orderedLists.clear(collectionId: ApplicationSpecificOrderedItemListCollectionId.browserRecentlyVisited)
}

func recentlyVisitedLinks(engine: TelegramEngine) -> Signal<[TelegramMediaWebpage], NoError> {
    return engine.data.subscribe(TelegramEngine.EngineData.Item.OrderedLists.ListItems(collectionId: ApplicationSpecificOrderedItemListCollectionId.browserRecentlyVisited))
    |> map { items -> [TelegramMediaWebpage] in
        var result: [TelegramMediaWebpage] = []
        for item in items {
            if let link = item.contents.get(RecentVisitedLinkItem.self) {
                result.append(link.webPage)
            }
        }
        return relayOneRowPerPage(result)
    }
}

/// RELAY (BROW-066): one row per page, as the phone's typing list (RelayBrowserKit StartSuggestions, BROW-064): the
/// same title on the same host and page is one row, whatever the address's query, fragment or a tab's last segment
/// ("…/pull/1/files" is "…/pull/1"; numbers and ids stay their own pages). The newest visit keeps the row.
func relayOneRowPerPage(_ pages: [TelegramMediaWebpage]) -> [TelegramMediaWebpage] {
    var seen = Set<String>()
    var result: [TelegramMediaWebpage] = []
    for page in pages {
        guard case let .Loaded(content) = page.content, let components = URLComponents(string: content.url) else {
            result.append(page)
            continue
        }
        var host = (components.host ?? "").lowercased()
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        var display = host + path
        let parts = display.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count >= 3, let last = parts.last, !last.isEmpty, last.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) {
            display = parts.dropLast().joined(separator: "/")
        }
        if seen.insert(display + "\u{1}" + (content.title ?? "")).inserted {
            result.append(page)
        }
    }
    return result
}
