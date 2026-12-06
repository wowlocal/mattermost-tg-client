import Foundation

/// The site of a page: what a route, the lease and the import filter key on (docs/relay-cloud-wire.md: the registrable
/// domain, eTLD+1, lower case). There is no public suffix list API on iOS, so the common multi-label suffixes are
/// listed here; a suffix missing from the list makes a site one label too wide (`a.example.co.xx` and `b.example.co.xx`
/// share `co.xx`), which only makes the hold coarser, never lets two holders in.
///
/// The lab's rules (the wire): a plain IP host is its own site; `*.sslip.io` and `*.nip.io` hosts of an IP are the IP
/// with the suffix (`lab.127.0.0.1.sslip.io` → `127.0.0.1.sslip.io`, `x.127-0-0-1.nip.io` → `127-0-0-1.nip.io`);
/// `localtest.me` is a suffix (`a.lab.localtest.me` → `lab.localtest.me`); `localhost` and its subdomains are
/// `localhost`. The plugin (0.16.0) uses the full public suffix list; a suffix missing here makes the phone's site one
/// label wider than the plugin's, so the phone's lease is coarser, never looser.
public enum CloudSite {
    /// Multi-label public suffixes (a subset of the public suffix list: the ICANN second levels in wide use and the
    /// private suffixes where unrelated people's sites live side by side).
    static let multiLabelSuffixes: Set<String> = [
        // ICANN second levels
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk", "sch.uk", "nhs.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "asn.au", "id.au",
        "co.nz", "net.nz", "org.nz", "govt.nz", "ac.nz",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "gr.jp", "ad.jp", "ed.jp", "lg.jp",
        "co.kr", "or.kr", "ne.kr", "go.kr", "ac.kr", "re.kr",
        "com.br", "net.br", "org.br", "gov.br", "edu.br",
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
        "com.hk", "net.hk", "org.hk", "edu.hk", "gov.hk",
        "com.tw", "net.tw", "org.tw", "edu.tw", "gov.tw",
        "com.sg", "net.sg", "org.sg", "edu.sg", "gov.sg",
        "co.in", "net.in", "org.in", "gov.in", "ac.in", "firm.in", "gen.in", "ind.in",
        "com.mx", "net.mx", "org.mx", "gob.mx", "edu.mx",
        "com.ar", "net.ar", "org.ar", "gob.ar",
        "com.tr", "net.tr", "org.tr", "gov.tr", "edu.tr",
        "co.za", "org.za", "net.za", "gov.za", "ac.za",
        "co.il", "org.il", "net.il", "ac.il", "gov.il",
        "com.ua", "net.ua", "org.ua", "kiev.ua", "in.ua",
        "com.ru", "net.ru", "org.ru", "spb.ru", "msk.ru",
        "co.id", "or.id", "ac.id", "go.id", "web.id",
        "com.my", "net.my", "org.my", "gov.my", "edu.my",
        "com.ph", "net.ph", "org.ph", "gov.ph", "edu.ph",
        "com.vn", "net.vn", "org.vn", "gov.vn", "edu.vn",
        "co.th", "in.th", "or.th", "ac.th", "go.th",
        "com.pl", "net.pl", "org.pl", "gov.pl", "edu.pl",
        "com.es", "org.es", "nom.es", "gob.es", "edu.es",
        "com.pt", "org.pt", "gov.pt", "edu.pt",
        "com.co", "net.co", "org.co", "gov.co", "edu.co",
        "com.pe", "net.pe", "org.pe", "gob.pe",
        "com.eg", "net.eg", "org.eg", "gov.eg", "edu.eg",
        "com.sa", "net.sa", "org.sa", "gov.sa", "edu.sa",
        "com.pk", "net.pk", "org.pk", "gov.pk", "edu.pk",
        "co.ke", "or.ke", "ne.ke", "go.ke", "ac.ke",
        "com.ng", "net.ng", "org.ng", "gov.ng", "edu.ng",
        // Private suffixes: hosting where each subdomain is someone else's site.
        "github.io", "githubusercontent.com", "gitlab.io", "herokuapp.com", "vercel.app", "netlify.app",
        "pages.dev", "workers.dev", "web.app", "firebaseapp.com", "appspot.com", "blogspot.com",
        "azurewebsites.net", "cloudfront.net", "s3.amazonaws.com", "elasticbeanstalk.com", "fly.dev",
        "onrender.com", "ngrok.io", "ngrok-free.app", "ngrok.app", "glitch.me", "repl.co", "replit.app",
        "surge.sh", "now.sh", "fastly.net", "myshopify.com", "wordpress.com", "tumblr.com", "wixsite.com",
        "localtest.me",
    ]

    /// The site of a host (lower case, no trailing dot, IPv6 without brackets).
    public static func site(ofHost rawHost: String) -> String {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host.contains(":") || CloudSite.isIPv4(host) {
            return host
        }
        if host == "localhost" || host.hasSuffix(".localhost") {
            // As the plugin: localhost and its subdomains are one site.
            return "localhost"
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.count <= 1 {
            return host
        }
        // The lab: an IP inside an sslip.io / nip.io name.
        for suffix in ["sslip.io", "nip.io"] where host == suffix || host.hasSuffix("." + suffix) {
            let before = Array(labels.dropLast(2))
            if before.isEmpty {
                return host
            }
            if before.count >= 4, before.suffix(4).allSatisfy({ CloudSite.isOctet($0) }) {
                return (before.suffix(4) + [suffix]).joined(separator: ".")
            }
            return before.last! + "." + suffix
        }
        // The longest listed suffix decides (eTLD+1); otherwise the last two labels.
        for take in stride(from: min(labels.count - 1, 3), through: 2, by: -1) {
            let suffix = labels.suffix(take).joined(separator: ".")
            if CloudSite.multiLabelSuffixes.contains(suffix) {
                return labels.suffix(take + 1).joined(separator: ".")
            }
        }
        if labels.count >= 2, CloudSite.multiLabelSuffixes.contains(host) {
            // The suffix itself (a page at github.io): its own site.
            return host
        }
        return labels.suffix(2).joined(separator: ".")
    }

    /// The site of a web page's URL; nil for anything but http(s).
    public static func site(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else {
            return nil
        }
        return CloudSite.site(ofHost: host)
    }

    public static func site(ofURLString string: String) -> String? {
        return URL(string: string).flatMap { CloudSite.site(of: $0) }
    }

    /// `scheme://host[:port]`.
    public static func origin(of url: URL) -> String {
        return "\(url.scheme ?? "https")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")"
    }

    /// A cookie's domain covers the host (`.example.com` and `example.com` cover `www.example.com`).
    public static func matches(cookieDomain domain: String, host: String) -> Bool {
        let d = (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased()
        let h = host.lowercased()
        return h == d || h.hasSuffix("." + d)
    }

    /// A cookie's identity: `name|domain|path`, lower case, the domain without its dot.
    public static func cookieKey(name: String, domain: String, path: String?) -> String {
        return "\(name)|\(domain.hasPrefix(".") ? String(domain.dropFirst()) : domain)|\(path ?? "/")".lowercased()
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { CloudSite.isOctet(String($0)) }
    }

    static func isOctet(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= 3, label.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(label) else {
            return false
        }
        return value <= 255
    }
}

/// The import filter (finding 12): state from the cloud is applied only for the sites of the hand-off it answers, and
/// for the hosts the phone itself named for those pages (an identity provider's cookie the page signed in with).
public struct CloudImportFilter: Equatable {
    public var sites: Set<String>
    public var hosts: Set<String>

    public init(sites: Set<String>, hosts: Set<String> = []) {
        self.sites = Set(sites.map { $0.lowercased() })
        self.hosts = Set(hosts.map { $0.lowercased() })
    }

    public func allows(cookieDomain domain: String) -> Bool {
        let bare = (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased()
        if self.sites.contains(CloudSite.site(ofHost: bare)) {
            return true
        }
        return self.hosts.contains { CloudSite.matches(cookieDomain: domain, host: $0) }
    }

    public func allows(origin: String) -> Bool {
        guard let url = URL(string: origin), let host = url.host?.lowercased() else {
            return false
        }
        return self.sites.contains(CloudSite.site(ofHost: host)) || self.hosts.contains(host)
    }

    public func allows(url: String) -> Bool {
        guard let parsed = URL(string: url), let host = parsed.host?.lowercased(), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return self.sites.contains(CloudSite.site(ofHost: host)) || self.hosts.contains(host)
    }
}
