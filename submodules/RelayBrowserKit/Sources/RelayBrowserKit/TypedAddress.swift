import Foundation

/// What the address field makes of a typed address without a scheme (QA B7).
public enum TypedAddress {
    /// A local address — `localhost`, a `.local` name, a loopback, private or link-local IPv4 literal, with an optional
    /// port and path — opens over http, as Safari opens it: Telegram's `https://` on a dev server or a router failed
    /// without a word. Public hosts keep https.
    public static func opensOverHTTP(_ typed: String) -> Bool {
        let lower = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, !lower.contains("://"), !lower.contains(" ") else {
            return false
        }
        let hostAndPort = String(lower.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        let host = String(hostAndPort.prefix { $0 != ":" })
        if host == "localhost" || (host.hasSuffix(".local") && host.count > ".local".count) {
            return true
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return false
        }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(part), value <= 255 else {
                return false
            }
            octets.append(value)
        }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (192, 168), (169, 254):
            return true
        case (172, 16 ... 31):
            return true
        default:
            return false
        }
    }
}
