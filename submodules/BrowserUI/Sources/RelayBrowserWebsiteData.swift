import Foundation
import RelayBrowserKit
import UIKit
import WebKit
import AccountContext
import DeviceModel

/// Relay: what the in-app browser's web views are made with, for the code that must act as that browser outside it
/// (bot apps' `relay.fetch` and `relay.browse`, docs/relay-agent-browser.md, "Native helpers"): the website data store
/// a page gets (so the person's sign-ins are the same) and the user agent's application name.
public enum RelayBrowserWebsiteData {
    /// The store `BrowserWebContent` gives a page at `url`: the default store, or with the experimental PWA setting
    /// on (iOS 17+) one store per host, named by the UUID saved in `telegram-data/pwa/uuid_<host>` (made on first use,
    /// as the browser does). `perHost` says which.
    public static func dataStore(context: AccountContext, url: URL?) -> (store: WKWebsiteDataStore, perHost: Bool) {
        if context.sharedContext.immediateExperimentalUISettings.enablePWA, #available(iOS 17.0, *), let host = url?.host {
            let rootPath = context.sharedContext.applicationBindings.containerPath + "/telegram-data"
            let pwaPath = rootPath + "/pwa"
            let uuidPath = pwaPath + "/uuid_\(host)"
            let uuid: UUID
            if let value = try? String(contentsOf: URL(fileURLWithPath: uuidPath), encoding: .utf8), let parsed = UUID(uuidString: value) {
                uuid = parsed
            } else {
                uuid = UUID()
                let _ = try? FileManager.default.createDirectory(at: URL(fileURLWithPath: pwaPath), withIntermediateDirectories: true)
                let _ = try? uuid.uuidString.write(to: URL(fileURLWithPath: uuidPath), atomically: true, encoding: .utf8)
            }
            return (WKWebsiteDataStore(forIdentifier: uuid), true)
        }
        return (WKWebsiteDataStore.default(), false)
    }

    /// The browser's `applicationNameForUserAgent` (Safari's tail: `Version/<iOS> Mobile/<build> Safari/604.1`).
    public static var applicationNameForUserAgent: String {
        func firmwareVersion() -> String? {
            var size = 0
            sysctlbyname("kern.osversion", nil, &size, nil, 0)
            var str = [CChar](repeating: 0, count: size)
            sysctlbyname("kern.osversion", &str, &size, nil, 0)
            return String(cString: str)
        }
        let osVersion = UIDevice.current.systemVersion
        let firmware = firmwareVersion() ?? "15E148"
        return DeviceModel.current.isIpad ? "Version/\(osVersion) Safari/605.1.15" : "Version/\(osVersion) Mobile/\(firmware) Safari/604.1"
    }
}

/// Relay: what the address field opens for what the person typed. An address (has a dot or a scheme, or is
/// localhost, and no spaces) opens as before (`explicitUrl`); anything else is a web search. The browser has no
/// search engine setting, so the search goes to DuckDuckGo (the agent browser's default page too).
func relayBrowserAddress(_ text: String, explicit: (String) -> String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if lower.contains("://") || lower.hasPrefix("about:") {
        return trimmed
    }
    if !trimmed.isEmpty, !trimmed.contains(" "), trimmed.contains(".") || lower.hasPrefix("localhost") || lower.hasPrefix("[") {
        // A local address (localhost, an IPv4 literal) opens over http, as Safari opens it: https on a dev server or a
        // router failed without a word (QA B7).
        if TypedAddress.opensOverHTTP(trimmed) {
            return "http://" + trimmed
        }
        return explicit(trimmed)
    }
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&+=?#")
    return "https://duckduckgo.com/?q=" + (trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
}
