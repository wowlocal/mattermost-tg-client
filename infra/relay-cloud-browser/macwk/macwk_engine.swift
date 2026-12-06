// macwk_engine: the Mac's own WebKit as the cloud browser's Reliable tier (infra/relay-cloud-browser), driven by the
// Python service over JSON lines. It links the app's own agent driver (RelayAgentBrowser, built for macOS), so a bot's
// commands run here with the phone's executor: `exec` (docs/relay-cloud-handoff.md, "Tiers").
//
//   ./build.sh            # → ~/relay-builds/cloudhandoff-cloud/macwk_engine
//
// Protocol (one JSON object per line on stdin and stdout):
//   request  {"id": <any>, "cmd": "...", ...params}
//   reply    {"id": <same>, "ok": true, ...} | {"id": <same>, "ok": false, "error": "..."}
//   event    {"event": "...", ...}  (no id): ready, nav, popup, pageClosed, message, dialog, crash
//
// A session is one browsing context: a non-persistent data store and its pages (WKWebViews, page 0 first; popups are
// appended). Each page sits in its own borderless window ordered to the back, with WebKit's visibility switches off so
// it keeps painting and running timers at full rate while the Mac is locked or the window is covered (from the
// remote-browser spike, mac_webkit.swift). Input is trusted: NSEvents sent into the page's background window.
//
// stdout carries cookie values, storage and JS results (the Python side needs them). stderr carries diagnostics only
// and never any of those.
import AppKit
import Foundation
import IOKit.pwr_mgt
import ImageIO
import UniformTypeIdentifiers
import WebKit
import RelayAgentBrowser

typealias JSON = [String: Any]

// MARK: - Output

let outLock = NSLock()

func emit(_ obj: JSON) {
    var data = (try? JSONSerialization.data(withJSONObject: jsonSafe(obj), options: [.withoutEscapingSlashes]))
        ?? (try! JSONSerialization.data(withJSONObject: ["id": jsonSafe(obj["id"]), "ok": false, "error": "reply not serializable"]))
    data.append(0x0A)
    outLock.lock()
    FileHandle.standardOutput.write(data)  // unbuffered: each line is flushed as it is written
    outLock.unlock()
}

func diag(_ s: String) { FileHandle.standardError.write(Data("macwk: \(s)\n".utf8)) }

/// Anything WebKit or Foundation hands back, made JSON-serializable (dates as epoch ms, data as base64).
func jsonSafe(_ v: Any?) -> Any {
    guard let v else { return NSNull() }
    if v is NSNull { return v }
    if let s = v as? String { return s }
    if let n = v as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return n.doubleValue.isFinite ? n : NSNull()
    }
    if let d = v as? Date { return d.timeIntervalSince1970 * 1000 }
    if let d = v as? Data { return d.base64EncodedString() }
    if let u = v as? URL { return u.absoluteString }
    if let a = v as? [Any] { return a.map { jsonSafe($0) } }
    if let o = v as? [AnyHashable: Any] {
        var r = JSON()
        for (k, x) in o { r["\(k.base)"] = jsonSafe(x) }
        return r
    }
    let m = Mirror(reflecting: v)
    if m.displayStyle == .optional { return m.children.first.map { jsonSafe($0.value) } ?? NSNull() }
    return String(describing: v)
}

struct EngineError: Error {
    let message: String
    init(_ m: String) { message = m }
}

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func num(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool? { (self[k] as? NSNumber)?.boolValue }
    func need(_ k: String) throws -> String {
        guard let s = str(k) else { throw EngineError("missing \"\(k)\"") }
        return s
    }
    func needNum(_ k: String) throws -> Double {
        guard let n = num(k) else { throw EngineError("missing number \"\(k)\"") }
        return n
    }
}

func ms(since t: Date) -> Int { Int((Date().timeIntervalSince(t) * 1000).rounded()) }
func sleepMS(_ ms: Double) async { try? await Task.sleep(nanoseconds: UInt64(ms * 1e6)) }

func screenLocked() -> Bool {
    let d = CGSessionCopyCurrentDictionary() as? [String: Any]
    return (d?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
}

// MARK: - Where a page may go (service/netpolicy.py, docs/relay-cloud-wire.md)

/// A cloud page loads only http(s) addresses of public hosts: no file: or other schemes, no host that is or resolves to
/// loopback, private, link-local, shared or reserved addresses, no local names (localhost, *.internal,
/// host.docker.internal). The lab's loopback hosts pass only when named in RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS, which is
/// also the only place an unverifiable certificate is accepted. Navigations (every frame, popups included) are decided
/// with the host resolved; subresources and WebSockets by a content rule list on the address as written.
enum NetPolicy {
    /// (base, wholeDomain): "*.x" and ".x" match x and its subdomains, anything else the exact host.
    static let allow: [(String, Bool)] = (ProcessInfo.processInfo.environment["RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS"] ?? "")
        .replacingOccurrences(of: ",", with: " ").split(separator: " ").compactMap { raw in
            var p = raw.lowercased()
            while p.hasSuffix(".") { p.removeLast() }
            if p.hasPrefix("*.") { return (String(p.dropFirst(2)), true) }
            if p.hasPrefix(".") { return (String(p.dropFirst()), true) }
            return p.isEmpty ? nil : (p, false)
        }
    static let blockedNames: Set<String> = ["localhost", "host.docker.internal", "gateway.docker.internal", "kubernetes.docker.internal",
                                            "metadata", "metadata.google.internal", "instance-data", "host.containers.internal"]
    static let blockedSuffixes = [".localhost", ".internal", ".local", ".home.arpa"]

    static func clean(_ host: String) -> String {
        var h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    static func allowlisted(_ host: String) -> Bool {
        let h = clean(host)
        return !h.isEmpty && allow.contains { base, whole in h == base || (whole && h.hasSuffix("." + base)) }
    }

    static func nameRefused(_ host: String) -> Bool {
        let h = clean(host)
        return blockedNames.contains(h) || blockedSuffixes.contains { h.hasSuffix($0) }
    }

    static func v4Refused(_ b: [UInt8]) -> Bool {
        let (a, c) = (b[0], b[1])
        return a == 0 || a == 10 || a == 127 || a >= 224 || (a == 169 && c == 254) || (a == 172 && (16...31).contains(c)) ||
            (a == 192 && c == 168) || (a == 100 && (64...127).contains(c)) || (a == 192 && c == 0 && b[2] == 0) ||
            (a == 198 && (c == 18 || c == 19))
    }

    /// Whether a numeric address may not be reached (nil: not an address).
    static func addressRefused(_ s: String) -> Bool? {
        let h = clean(s).split(separator: "%").first.map(String.init) ?? ""
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 {
            return v4Refused(withUnsafeBytes(of: v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, h, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b.allSatisfy({ $0 == 0 }) || (b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1) { return true }   // ::, ::1
            if b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || b[0] == 0xff { return true }  // ULA, link-local, multicast
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return v4Refused(Array(b[12..<16])) }  // ::ffff:v4
            if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b { return v4Refused(Array(b[12..<16])) }  // 64:ff9b::/96
            if b[0] == 0x20 && b[1] == 0x02 { return v4Refused(Array(b[2..<6])) }                                   // 6to4
            return false
        }
        return nil
    }

    static func resolveRefused(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0,
                             ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return false }  // unresolvable: the load fails anyway
        defer { freeaddrinfo(first) }
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0,
               addressRefused(String(cString: buf)) == true {
                return true
            }
            p = ai.pointee.ai_next
        }
        return false
    }

    /// The verdict without resolving: true/false, or nil when the host must be resolved.
    static func staticVerdict(_ url: URL) -> (Bool?, String) {
        let scheme = (url.scheme ?? "").lowercased()
        if ["about", "blob", "data"].contains(scheme) { return (true, "") }
        guard scheme == "http" || scheme == "https" else { return (false, "scheme \(scheme)") }
        guard let host = url.host, !host.isEmpty else { return (false, "no host") }
        if allowlisted(host) { return (true, "") }
        if nameRefused(host) { return (false, "a local name") }
        if let refused = addressRefused(host) { return (!refused, refused ? "a non-public address" : "") }
        return (nil, "")
    }

    @MainActor static var cache: [String: (Date, Bool)] = [:]

    /// The decision for a navigation, on the main actor (the host resolved off it, cached 30 s).
    @MainActor static func decide(_ url: URL, _ done: @escaping @MainActor (Bool, String) -> Void) {
        let (verdict, why) = staticVerdict(url)
        if let verdict { done(verdict, why); return }
        let host = clean(url.host ?? "")
        if let hit = cache[host], Date().timeIntervalSince(hit.0) < 30 { done(hit.1, hit.1 ? "" : "resolves to a non-public address"); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let refused = resolveRefused(host)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if cache.count > 2000 { cache.removeAll() }
                    cache[host] = (Date(), !refused)
                    done(!refused, refused ? "resolves to a non-public address" : "")
                }
            }
        }
    }

    /// Subresources and WebSockets (no navigation policy sees them): addresses written as a local name or a
    /// non-public literal address. A lab host from the allowlist is let through again by a later rule.
    static func ruleListJSON() -> String {
        let hosts = [#"127\."#, #"10\."#, #"0\."#, #"192\.168\."#, #"169\.254\."#, #"172\.1[6-9]\."#, #"172\.2[0-9]\."#,
                     #"172\.3[0-1]\."#, #"100\.6[4-9]\."#, #"100\.[7-9][0-9]\."#, #"100\.1[0-1][0-9]\."#, #"100\.12[0-7]\."#,
                     #"localhost[:/]"#, #"[^/:@]*\.localhost[:/]"#, #"[^/:@]*\.internal[:/]"#, #"[^/:@]*\.local[:/]"#,
                     #"metadata[:/]"#, #"\[::1\]"#, #"\[::\]"#, #"\[f[cd][0-9a-f]*:"#, #"\[fe[89ab][0-9a-f]*:"#,
                     #"\[::ffff:"#]
        var rules: [[String: Any]] = []
        for h in hosts {
            rules.append(["trigger": ["url-filter": "^[a-z]+://([^/@]*@)?" + h], "action": ["type": "block"]])
        }
        for (base, whole) in allow {
            let esc = NSRegularExpression.escapedPattern(for: base)
            let filter = "^[a-z]+://([^/@]*@)?" + (whole ? "([^/:@]*\\.)?" : "") + esc + "[:/]"
            rules.append(["trigger": ["url-filter": filter], "action": ["type": "ignore-previous-rules"]])
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor static var ruleList: WKContentRuleList?

    @MainActor static func compileRuleList() async {
        if ruleList != nil { return }
        do {
            ruleList = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "relay-cloud-netpolicy",
                                                                                          encodedContentRuleList: ruleListJSON())
        } catch {
            diag("the address rule list did not compile: \((error as NSError).localizedDescription); navigations are still checked")
        }
    }
}

// MARK: - Data stores left by a helper that died

/// Each session has a persistent data store of its own (Cache Storage needs it), deleted on close. A helper that is
/// killed or crashes leaves its stores behind, so every store is listed with its helper's pid in a small registry
/// (RELAY_CLOUD_MACWK_STORES, default ~/Library/Application Support/relay-cloud-macwk/stores.json), and at start the
/// stores of helpers that are gone are removed. Stores of a live helper (another tier, a test run) are left alone.
enum StoreRegistry {
    static let url: URL = {
        if let p = ProcessInfo.processInfo.environment["RELAY_CLOUD_MACWK_STORES"], !p.isEmpty { return URL(fileURLWithPath: p) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("relay-cloud-macwk/stores.json")
    }()

    /// Runs change on the registry under an exclusive file lock (several helpers may share it).
    static func update(_ change: (inout [String: Int32]) -> Void) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        var entries: [String: Int32] = [:]
        if let data = try? Data(contentsOf: url), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: NSNumber] {
            entries = obj.mapValues { $0.int32Value }
        }
        change(&entries)
        if let data = try? JSONSerialization.data(withJSONObject: entries) { try? data.write(to: url, options: .atomic) }
    }

    static func add(_ id: UUID) { update { $0[id.uuidString] = getpid() } }
    static func remove(_ id: UUID) { update { $0[id.uuidString] = nil } }

    static func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Where WebKit keeps the persistent store of an identifier for this executable.
    static func storeDirectory(_ id: UUID) -> URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library")
        return lib.appendingPathComponent("WebKit/\(ProcessInfo.processInfo.processName)/WebsiteDataStore/\(id.uuidString.lowercased())")
    }

    /// At start: the stores of helpers that are gone, removed from disk (WebKit's own removal calls hang in a
    /// helper that has no web view yet; nothing in this process uses those stores).
    static func cleanStale() {
        var stale: [UUID] = []
        update { entries in
            for (id, pid) in entries where !alive(pid) {
                if let u = UUID(uuidString: id) { stale.append(u) }
                entries[id] = nil
            }
        }
        var removed = 0
        for id in stale where (try? FileManager.default.removeItem(at: storeDirectory(id))) != nil { removed += 1 }
        if !stale.isEmpty { diag("removed \(removed) of \(stale.count) data store(s) left by a helper that is gone") }
    }
}

// MARK: - JavaScript

/// The engine's own isolated world: counters for wheel and key events, so scroll and type can tell whether the
/// trusted events reached the page (listeners in another world see the same DOM events).
let engineWorld = WKContentWorld.world(name: "relay-engine")
let probeScript = """
(() => { if (window.__relayEngine) return; const s = window.__relayEngine = {wheel: 0, keydown: 0};
  addEventListener('wheel', () => { s.wheel++; }, {capture: true, passive: true});
  addEventListener('keydown', () => { s.keydown++; }, true); })();
"""

/// callAsyncJavaScript with the body wrapped so `undefined` comes back as null (a nil result trips WebKit's Swift
/// overlay); a JS exception throws its message.
@MainActor
func callJS(_ web: WKWebView, _ body: String, args: JSON = [:], world: WKContentWorld) async throws -> Any {
    let wrapped = "const __relayResult = await (async () => {\n\(body)\n})();\nreturn __relayResult === undefined ? null : __relayResult;"
    return try await withCheckedThrowingContinuation { c in
        web.callAsyncJavaScript(wrapped, arguments: args, in: nil, in: world) { r in
            switch r {
            case .success(let v): c.resume(returning: v)
            case .failure(let e):
                let ne = e as NSError
                c.resume(throwing: EngineError((ne.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? ne.localizedDescription))
            }
        }
    }
}

struct Probe {
    var wheel = 0, keydown = 0
    var scrollY = 0.0
    var activeTag = ""
}

@MainActor
func probe(_ page: Page) async -> Probe {
    let code = "const s = window.__relayEngine || {wheel: 0, keydown: 0}; return [s.wheel, s.keydown, scrollY, (document.activeElement || {}).tagName || ''];"
    guard let a = try? await callJS(page.web, code, world: engineWorld) as? [Any], a.count == 4 else { return Probe() }
    return Probe(wheel: (a[0] as? NSNumber)?.intValue ?? 0, keydown: (a[1] as? NSNumber)?.intValue ?? 0,
                 scrollY: (a[2] as? NSNumber)?.doubleValue ?? 0, activeTag: (a[3] as? String) ?? "")
}

// MARK: - Cookies

/// The phone's cookie shape → HTTPCookie. A domain without a leading dot gives a host-only cookie (as a Set-Cookie
/// without Domain does); `__Host-` cookies are forced host-only, Secure and path "/", `__Secure-` ones Secure.
func makeCookie(_ d: JSON) -> HTTPCookie? {
    guard let name = d.str("name"), let value = d.str("value"), var domain = d.str("domain"), !domain.isEmpty else { return nil }
    var path = d.str("path") ?? "/"
    var secure = d.bool("secure") ?? false
    if name.hasPrefix("__Host-") {
        while domain.hasPrefix(".") { domain.removeFirst() }
        path = "/"
        secure = true
    } else if name.hasPrefix("__Secure-") {
        secure = true
    }
    var p: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
    if secure { p[.secure] = "TRUE" }
    if let e = d.num("expires"), d.bool("session") != true {
        p[.expires] = Date(timeIntervalSince1970: e)
    } else {
        p[.discard] = "TRUE"
    }
    switch d.str("sameSite")?.lowercased() {
    case "lax": p[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
    case "strict": p[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
    default: break  // "none" / absent: WebKit applies no SameSite restriction
    }
    if d.bool("httpOnly") == true { p[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
    // CHIPS: a partitioned cookie keeps its partition (the top-level site, e.g. "https://sslip.io")
    if let part = d.str("partition"), !part.isEmpty { p[HTTPCookiePropertyKey("StoragePartition")] = part }
    return HTTPCookie(properties: p)
}

func cookieJSON(_ c: HTTPCookie) -> JSON {
    var d: JSON = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path, "secure": c.isSecure,
                   "httpOnly": c.isHTTPOnly, "session": c.isSessionOnly, "hostOnly": !c.domain.hasPrefix(".")]
    if let e = c.expiresDate { d["expires"] = e.timeIntervalSince1970 }
    if let s = c.sameSitePolicy { d["sameSite"] = s.rawValue.lowercased() }
    if let part = c.properties?[HTTPCookiePropertyKey("StoragePartition")] as? String, !part.isEmpty { d["partition"] = part }
    return d
}

func sameCookie(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
    a.name == b.name && a.domain.lowercased() == b.domain.lowercased() && a.path == b.path
}

// MARK: - Keys

/// US-layout key codes, so event.code is realistic for ASCII text; other characters go as key code 0 with their text.
let asciiKeyCodes: [Character: UInt16] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
    "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, " ": 49,
]
let shiftedASCII: [Character: Character] = [
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=",
    "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
]

struct NamedKey { let code: UInt16; let chars: String; let flags: NSEvent.ModifierFlags }
let namedKeys: [String: NamedKey] = [
    "Enter": NamedKey(code: 36, chars: "\r", flags: []),
    "Backspace": NamedKey(code: 51, chars: "\u{7f}", flags: []),
    "Tab": NamedKey(code: 48, chars: "\t", flags: []),
    "Escape": NamedKey(code: 53, chars: "\u{1b}", flags: []),
    "Space": NamedKey(code: 49, chars: " ", flags: []),
    "ArrowUp": NamedKey(code: 126, chars: "\u{F700}", flags: [.numericPad, .function]),
    "ArrowDown": NamedKey(code: 125, chars: "\u{F701}", flags: [.numericPad, .function]),
    "ArrowLeft": NamedKey(code: 123, chars: "\u{F702}", flags: [.numericPad, .function]),
    "ArrowRight": NamedKey(code: 124, chars: "\u{F703}", flags: [.numericPad, .function]),
    "Delete": NamedKey(code: 117, chars: "\u{F728}", flags: [.function]),
    "Home": NamedKey(code: 115, chars: "\u{F729}", flags: [.function]),
    "End": NamedKey(code: 119, chars: "\u{F72B}", flags: [.function]),
    "PageUp": NamedKey(code: 116, chars: "\u{F72C}", flags: [.function]),
    "PageDown": NamedKey(code: 121, chars: "\u{F72D}", flags: [.function]),
]

// MARK: - Page

enum NavResult { case finished, failed(String), timeout }

@MainActor
final class Page: NSObject, WKNavigationDelegate {
    let index: Int
    weak var session: Session?
    let web: WKWebView
    let window: NSWindow
    var mainStatus: Int?
    private(set) var isClosed = false
    private var waiters: [Int: (nav: WKNavigation?, cont: CheckedContinuation<NavResult, Never>)] = [:]
    private var nextWaiter = 0
    private static var eventNumber = 0

    init(session: Session, index: Int, configuration: WKWebViewConfiguration) {
        let size = session.viewport
        let web = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        // With the Mac locked or the window occluded WebKit would hide the page (visibilityState "hidden", no rAF,
        // ~1 Hz timers); this switch and the two preferences in Session turn that off.
        if web.responds(to: Selector(("_setWindowOcclusionDetectionEnabled:"))) {
            web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
        }
        if let ua = session.ua { web.customUserAgent = ua }
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)   // light, as the phone's default; pages follow the window
        web.appearance = NSAppearance(named: .aqua)
        window.contentView = web
        self.index = index
        self.session = session
        self.web = web
        self.window = window
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = session
        window.orderBack(nil)  // shown, behind everything: WebKit runs the page at full rate
    }

    var pid: Int? {
        guard web.responds(to: Selector(("_webProcessIdentifier"))),
              let n = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue, n > 0 else { return nil }
        return n
    }

    // Navigation waits: resolved by the navigation's didFinish or failure. A navigation cancelled by a newer one (a JS
    // redirect, a second load) hands its waiter over to whichever navigation finishes next.
    func navigate(timeout: Double, _ start: () -> WKNavigation?) async -> NavResult {
        if isClosed { return .failed("page closed") }
        mainStatus = nil
        let id = nextWaiter
        nextWaiter += 1
        return await withCheckedContinuation { c in
            waiters[id] = (nil, c)
            let nav = start()
            waiters[id]?.nav = nav
            Task { @MainActor [weak self] in
                await sleepMS(timeout * 1000)
                self?.resolve(id, .timeout)
            }
        }
    }

    private func resolve(_ id: Int, _ r: NavResult) {
        guard let w = waiters.removeValue(forKey: id) else { return }
        w.cont.resume(returning: r)
    }

    private func failed(_ navigation: WKNavigation!, _ error: Error) {
        let e = error as NSError
        let cancelled = e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled
        for (id, w) in waiters where w.nav == nil || w.nav === navigation {
            if cancelled { waiters[id]?.nav = nil } else { resolve(id, .failed(e.localizedDescription)) }
        }
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        session?.event(["event": "nav", "page": index, "url": w.url?.absoluteString ?? ""])
        for (id, wt) in waiters where wt.nav == nil || wt.nav === navigation { resolve(id, .finished) }
    }

    func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(navigation, error) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(navigation, error) }

    /// The address rule (NetPolicy) for every navigation of this page: its frames, redirects and the loads it starts.
    func webView(_ w: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        NetPolicy.decide(url) { [weak self] ok, why in
            if !ok {
                diag("navigation refused (\(why))")
                self?.session?.event(["event": "blocked", "page": self?.index ?? -1, "reason": why])
            }
            decisionHandler(ok ? .allow : .cancel)
        }
    }

    func webView(_ w: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let r = navigationResponse.response as? HTTPURLResponse { mainStatus = r.statusCode }
        decisionHandler(.allow)
    }

    // TLS: the configured lab hosts only (RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS); everything else gets WebKit's default.
    func webView(_ w: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust, NetPolicy.allowlisted(space.host),
           let trust = space.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        diag("web content process ended (session page \(index))")
        session?.event(["event": "crash", "page": index])
        for id in waiters.keys { resolve(id, .failed("web content process ended")) }
    }

    // MARK: Input (trusted NSEvents into the background window)

    private func nextEventNumber() -> Int { Page.eventNumber += 1; return Page.eventNumber }

    func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double) {
        // Window coordinates start at the bottom left; the web view fills the window.
        let pt = NSPoint(x: x, y: Double(web.frame.height) - y)
        let down = type == .leftMouseDown
        guard let e = NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: nextEventNumber(),
                                         clickCount: type == .mouseMoved ? 0 : 1, pressure: down ? 1 : 0) else { return }
        window.sendEvent(e)
    }

    /// Resumes once WebKit has handed every pending mouse event to the page (private SPI; immediately without it).
    func afterPendingMouseEvents() async -> Bool {
        let sel = Selector(("_doAfterProcessingAllPendingMouseEvents:"))
        guard web.responds(to: sel) else { return false }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let block: @convention(block) () -> Void = { c.resume() }
            web.perform(sel, with: block)
        }
        return true
    }

    func wheel(dy: Double) -> Bool {
        let centre = NSPoint(x: web.frame.width / 2, y: web.frame.height / 2)
        let screenPt = window.convertPoint(toScreen: centre)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(clamping: Int((-dy).rounded())), wheel2: 0, wheel3: 0) else { return false }
        cg.location = CGPoint(x: screenPt.x, y: primaryHeight - screenPt.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        guard let e = NSEvent(cgEvent: cg) else { return false }
        if e.window === window {
            window.sendEvent(e)
        } else {
            web.scrollWheel(with: e)
        }
        return true
    }

    func key(code: UInt16, chars: String, ignoring: String, flags: NSEvent.ModifierFlags) {
        if window.firstResponder !== web { window.makeFirstResponder(web) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: code) {
                window.sendEvent(e)
            }
        }
    }

    func typeCharacter(_ ch: Character) {
        if ch == "\n" || ch == "\r" { let k = namedKeys["Enter"]!; key(code: k.code, chars: k.chars, ignoring: k.chars, flags: []); return }
        if ch == "\t" { let k = namedKeys["Tab"]!; key(code: k.code, chars: k.chars, ignoring: k.chars, flags: []); return }
        let s = String(ch)
        if let code = asciiKeyCodes[ch] {
            key(code: code, chars: s, ignoring: s, flags: [])
        } else if ch.isASCII, ch.isUppercase, let code = asciiKeyCodes[Character(ch.lowercased())] {
            key(code: code, chars: s, ignoring: ch.lowercased(), flags: [.shift])
        } else if let base = shiftedASCII[ch], let code = asciiKeyCodes[base] {
            key(code: code, chars: s, ignoring: String(base), flags: [.shift])
        } else {
            key(code: 0, chars: s, ignoring: s, flags: [])
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        for id in waiters.keys { resolve(id, .failed("page closed")) }
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
}

// MARK: - Session

@MainActor
final class RelayHandler: NSObject, WKScriptMessageHandler {
    weak var session: Session?
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let s = session else { return }
        s.event(["event": "message", "page": s.page(for: message.webView)?.index ?? -1, "body": jsonSafe(message.body)])
    }
}

@MainActor
final class Session: NSObject, WKUIDelegate {
    let id: String
    let viewport: CGSize
    let ua: String?
    let configuration: WKWebViewConfiguration
    let storeID: UUID
    private(set) var pages: [Page?] = []
    private let handler = RelayHandler()
    /// The bot's commands on this session (`exec`): the app's executor, its index map kept across commands.
    lazy var agentHost = CloudAgentHost(session: self)
    lazy var executor = AgentBrowserExecutor(host: agentHost)

    init(id: String, viewport: CGSize, ua: String?, initScripts: [String]) {
        self.id = id
        self.viewport = viewport
        self.ua = ua
        let c = WKWebViewConfiguration()
        // a persistent store of its own per session, deleted on close: in a non-persistent store on macOS, Cache
        // Storage written by a page is gone on the next navigation (measured), which breaks sites that keep tokens there
        self.storeID = UUID()
        StoreRegistry.add(self.storeID)
        c.websiteDataStore = WKWebsiteDataStore(forIdentifier: self.storeID)
        for key in ["hiddenPageDOMTimerThrottlingEnabled", "pageVisibilityBasedProcessSuppressionEnabled"] {
            let sel = Selector("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")
            if c.preferences.responds(to: sel) { c.preferences.setValue(false, forKey: key) }
        }
        if #available(macOS 14.0, *) { c.preferences.inactiveSchedulingPolicy = .none }
        c.preferences.javaScriptCanOpenWindowsAutomatically = true  // window.open without a user gesture opens a page
        let ucc = c.userContentController
        for s in initScripts {
            ucc.addUserScript(WKUserScript(source: s, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        ucc.addUserScript(WKUserScript(source: probeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: engineWorld))
        if let rules = NetPolicy.ruleList { ucc.add(rules) }
        configuration = c
        super.init()
        handler.session = self
        ucc.add(handler, contentWorld: .page, name: "relay")
    }

    func event(_ e: JSON) {
        var e = e
        e["session"] = id
        emit(e)
    }

    func page(_ i: Int?) throws -> Page {
        let i = i ?? 0
        guard i >= 0, i < pages.count, let p = pages[i] else { throw EngineError("no page \(i) in session \(id)") }
        return p
    }

    func page(for web: WKWebView?) -> Page? {
        guard let web else { return nil }
        return pages.lazy.compactMap { $0 }.first { $0.web === web }
    }

    var top: Int? { pages.lastIndex { $0 != nil } }
    var openPages: [Page] { pages.compactMap { $0 } }

    @discardableResult
    func addPage(_ c: WKWebViewConfiguration) -> Page {
        let p = Page(session: self, index: pages.count, configuration: c)
        pages.append(p)
        return p
    }

    func closePage(_ i: Int) {
        guard i >= 0, i < pages.count else { return }
        pages[i]?.close()
        pages[i] = nil
    }

    func closeAll() {
        for i in pages.indices { closePage(i) }
        configuration.userContentController.removeAllScriptMessageHandlers()
        configuration.userContentController.removeAllUserScripts()
    }

    // Popups (window.open, target=_blank) become pages of this session; WebKit requires the given configuration.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let opener = page(for: webView)?.index ?? -1
        let p = addPage(configuration)
        event(["event": "popup", "page": p.index, "opener": opener, "url": navigationAction.request.url?.absoluteString ?? ""])
        return p.web
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let p = page(for: webView) else { return }
        event(["event": "pageClosed", "page": p.index])
        closePage(p.index)
    }

    // Dialogs are answered at once (alert dismissed, confirm accepted, prompt gets its default) and reported.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        event(["event": "dialog", "page": page(for: webView)?.index ?? -1, "kind": "alert", "message": message])
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        event(["event": "dialog", "page": page(for: webView)?.index ?? -1, "kind": "confirm", "message": message])
        completionHandler(true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        event(["event": "dialog", "page": page(for: webView)?.index ?? -1, "kind": "prompt", "message": prompt])
        completionHandler(defaultText)
    }
}

// MARK: - The executor's host

/// What the app's agent driver needs from the browser around it, answered for a cloud page: no person is here, so a
/// hand-over and a close are reported to the service (which brings the page back to the phone, or ends the task).
@MainActor
final class CloudAgentHost: AgentBrowserHost {
    weak var session: Session?
    var evalTrusted = false
    var evalOrigins: Set<String> = []
    var interruption: String?

    init(session: Session) {
        self.session = session
    }

    func agentWebView(open: Bool, url: URL?) async -> WKWebView? {
        guard let s = self.session, let top = s.top, let page = try? s.page(top) else { return nil }
        return page.web
    }

    func agentHandOver(command: AgentBrowserCommand, reason: String) -> Bool {
        self.session?.event(["event": "handover", "command": command.id, "reason": reason])
        return true
    }

    func agentCloseBrowser() {
        self.session?.event(["event": "closeBrowser"])
    }

    func agentInterruption() -> String? {
        return self.interruption
    }

    func agentActivity(_ text: String) {
        self.session?.event(["event": "activity", "text": text])
    }

    func agentApproveEval(_ request: AgentEvalRequest) async -> AgentEvalApproval {
        if self.evalTrusted {
            return .trusted
        }
        if self.evalOrigins.contains(request.origin) {
            return .site
        }
        // The person is not here to answer: the service answers needs_person.
        self.session?.event(["event": "evalNeedsPerson", "command": request.commandId, "origin": request.origin])
        return .denied
    }
}

// MARK: - Engine

@MainActor
final class Engine {
    static let shared = Engine()
    var sessions: [String: Session] = [:] {
        didSet { self.updatePowerAssertion() }
    }
    /// While any page is held, the Mac does not idle-sleep (the cloud's pages must keep running with the screen locked).
    private var powerAssertion: IOPMAssertionID = 0

    private func updatePowerAssertion() {
        if !self.sessions.isEmpty && self.powerAssertion == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Relay cloud browser holds pages" as CFString, &id) == kIOReturnSuccess {
                self.powerAssertion = id
                diag("power assertion on")
            }
        } else if self.sessions.isEmpty && self.powerAssertion != 0 {
            IOPMAssertionRelease(self.powerAssertion)
            self.powerAssertion = 0
            diag("power assertion off")
        }
    }

    func dispatch(_ msg: JSON) {
        let id = msg["id"] ?? NSNull()
        let cmd = msg.str("cmd") ?? ""
        Task { @MainActor in
            do {
                var r = try await self.run(cmd, msg)
                r["id"] = id
                r["ok"] = true
                emit(r)
            } catch let e as EngineError {
                emit(["id": id, "ok": false, "error": e.message])
            } catch {
                emit(["id": id, "ok": false, "error": (error as NSError).localizedDescription])
            }
        }
    }

    func session(_ p: JSON) throws -> Session {
        let sid = try p.need("session")
        guard let s = sessions[sid] else { throw EngineError("no session \(sid)") }
        return s
    }

    func run(_ cmd: String, _ p: JSON) async throws -> JSON {
        switch cmd {
        case "ping":
            return ["pong": true, "sessions": sessions.count, "screenLocked": screenLocked()]

        case "open":
            let sid = try p.need("session")
            if sessions[sid] != nil { throw EngineError("session \(sid) is already open") }
            let vp = p["viewport"] as? JSON
            let size = CGSize(width: vp?.num("width") ?? 402, height: vp?.num("height") ?? 874)
            let t = Date()
            await NetPolicy.compileRuleList()
            let s = Session(id: sid, viewport: size, ua: p.str("ua"), initScripts: (p["initScripts"] as? [String]) ?? [])
            sessions[sid] = s
            let page = s.addPage(s.configuration)
            return ["pages": 1, "pid": page.pid ?? NSNull(), "ms": ms(since: t)]

        case "setCookies":
            let s = try session(p)
            let store = s.configuration.websiteDataStore.httpCookieStore
            var made: [HTTPCookie] = []
            var failed: [String] = []
            for d in (p["cookies"] as? [JSON]) ?? [] {
                if let c = makeCookie(d) {
                    await store.setCookie(c)
                    made.append(c)
                } else {
                    failed.append(d.str("name") ?? "?")
                }
            }
            // setCookie reports nothing: count what the store actually holds afterwards.
            let all = await store.allCookies()
            var set = 0
            for c in made {
                if all.contains(where: { sameCookie($0, c) }) { set += 1 } else { failed.append(c.name) }
            }
            return ["set": set, "failed": failed.count, "failedNames": failed]

        case "cookies":
            let s = try session(p)
            let all = await s.configuration.websiteDataStore.httpCookieStore.allCookies()
            return ["cookies": all.map(cookieJSON)]

        case "deleteCookies":
            let s = try session(p)
            let store = s.configuration.websiteDataStore.httpCookieStore
            let all = await store.allCookies()
            var deleted = 0
            for d in (p["cookies"] as? [JSON]) ?? [] {
                guard let name = d.str("name") else { continue }
                let domain = d.str("domain")?.lowercased()
                let path = d.str("path")
                var matches = all.filter { $0.name == name && (domain == nil || $0.domain.lowercased() == domain) && (path == nil || $0.path == path) }
                if matches.isEmpty, let domain {  // ".example.com" and "example.com" name different cookies; fall back loosely
                    let bare = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    matches = all.filter { $0.name == name && $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == bare && (path == nil || $0.path == path) }
                }
                for c in matches { await store.deleteCookie(c); deleted += 1 }
            }
            return ["deleted": deleted]

        case "loadHTML":
            let page = try session(p).page(p.int("page"))
            let html = p.str("html") ?? "<!doctype html><title>blank</title>"
            let base = p.str("baseURL").flatMap { URL(string: $0) }
            let t = Date()
            let r = await page.navigate(timeout: 20) { page.web.loadHTMLString(html, baseURL: base) }
            return await navReply(page, r, t)

        case "load":
            let page = try session(p).page(p.int("page"))
            let s = try p.need("url")
            guard let url = URL(string: s), url.scheme != nil else { throw EngineError("bad url") }
            let t = Date()
            let r = await page.navigate(timeout: p.num("timeout") ?? 30) { page.web.load(URLRequest(url: url)) }
            return await navReply(page, r, t)

        case "eval":
            let page = try session(p).page(p.int("page"))
            let code = try p.need("code")
            let t = Date()
            let v = try await callJS(page.web, code, args: (p["args"] as? JSON) ?? [:], world: .page)
            return ["result": jsonSafe(v), "ms": ms(since: t)]

        case "state":
            let s = try session(p)
            let list: [JSON] = s.openPages.map {
                ["index": $0.index, "url": $0.web.url?.absoluteString ?? "", "title": $0.web.title ?? "",
                 "isLoading": $0.web.isLoading, "pid": $0.pid ?? NSNull()]
            }
            return ["pages": list, "top": s.top ?? NSNull()]

        case "snapshot":
            let s = try session(p)
            let page = try s.page(p.int("page") ?? s.top)
            return try await snapshot(page, scale: p.num("scale") ?? 1, quality: p.num("quality") ?? 60)

        case "tap":
            let page = try session(p).page(p.int("page"))
            let x = try p.needNum("x"), y = try p.needNum("y")
            let t = Date()
            if page.window.firstResponder !== page.web { page.window.makeFirstResponder(page.web) }
            page.mouse(.mouseMoved, x, y)
            page.mouse(.leftMouseDown, x, y)
            page.mouse(.leftMouseUp, x, y)
            let acked = await page.afterPendingMouseEvents()
            return ["ms": ms(since: t), "method": "nsevent", "acked": acked]

        case "scroll":
            let page = try session(p).page(p.int("page"))
            let dy = try p.needNum("dy")
            let t = Date()
            let before = await probe(page)
            var method = "js"
            if p.str("method") != "js", page.wheel(dy: dy) {
                let deadline = Date().addingTimeInterval(0.4)
                while Date() < deadline {
                    if await probe(page).wheel > before.wheel { method = "wheel"; break }
                    await sleepMS(10)
                }
            }
            if method == "js" {
                _ = try await callJS(page.web, "window.scrollBy(0, dy); return true;", args: ["dy": dy], world: engineWorld)
            } else {
                await sleepMS(30)  // let the scrolling thread apply the wheel delta
            }
            let after = await probe(page)
            return ["ms": ms(since: t), "method": method, "scrollY": after.scrollY, "moved": after.scrollY - before.scrollY]

        case "type":
            let page = try session(p).page(p.int("page"))
            let text = try p.need("text")
            let t = Date()
            var method = "insertText"
            if p.str("method") != "insertText" {
                let before = await probe(page)
                for ch in text { page.typeCharacter(ch) }
                let deadline = Date().addingTimeInterval(0.5 + 0.01 * Double(text.count))
                var seen = before.keydown
                while Date() < deadline {
                    seen = await probe(page).keydown
                    if seen >= before.keydown + text.count { break }
                    await sleepMS(5)
                }
                if seen > before.keydown {
                    method = "keys"
                } else if ["IFRAME", "FRAME"].contains(before.activeTag) {
                    method = "keys-unverified"  // focus is inside a frame, whose key events the main frame's counter cannot see
                }
            }
            if method == "insertText" {
                if page.window.firstResponder !== page.web { page.window.makeFirstResponder(page.web) }
                page.web.insertText(text)
            }
            return ["ms": ms(since: t), "method": method]

        case "key":
            let page = try session(p).page(p.int("page"))
            let name = try p.need("key")
            guard let k = namedKeys[name] else { throw EngineError("unknown key \(name); known: \(namedKeys.keys.sorted().joined(separator: ", "))") }
            let t = Date()
            let before = await probe(page)
            page.key(code: k.code, chars: k.chars, ignoring: k.chars, flags: k.flags)
            var delivered = false
            let deadline = Date().addingTimeInterval(0.3)
            while Date() < deadline {
                if await probe(page).keydown > before.keydown { delivered = true; break }
                await sleepMS(5)
            }
            return ["ms": ms(since: t), "method": "keys", "delivered": delivered]

        case "exec":
            // One bot command (the plugin's command event object) through the app's executor. `eval` carries the
            // task's eval state from the phone (trusted bot, granted origins); anything else the person must answer
            // is refused (needs_person, mapped by the service).
            let s = try session(p)
            guard let event = p["command"] as? JSON, let data = try? JSONSerialization.data(withJSONObject: event),
                  let command = AgentBrowserCommand.decode(data: data) else { throw EngineError("exec: not a command event") }
            let ev = p["eval"] as? JSON ?? [:]
            s.agentHost.evalTrusted = (ev["trusted"] as? Bool) ?? false
            s.agentHost.evalOrigins = Set((ev["origins"] as? [String]) ?? [])
            s.agentHost.interruption = nil
            let t = Date()
            let result = await s.executor.execute(command)
            let object = (try? JSONSerialization.jsonObject(with: result.json())) ?? ["ok": false, "error": "encode"]
            return ["result": object, "ms": ms(since: t)]

        case "interrupt":
            // The person brought the page back, or Stop: a long action (wait) ends early, the next one is refused.
            let s = try session(p)
            s.agentHost.interruption = p.str("reason") ?? "the page went back to the person's phone"
            return [:]

        case "closePage":
            let s = try session(p)
            let i = p.int("page") ?? 0
            _ = try s.page(i)
            s.closePage(i)
            return [:]

        case "close":
            let s = try session(p)
            s.closeAll()
            sessions[s.id] = nil
            let sid = s.storeID
            try? await Task.sleep(nanoseconds: 300_000_000)      // let the content process let go of the store
            try? await WKWebsiteDataStore.remove(forIdentifier: sid)
            StoreRegistry.remove(sid)
            return [:]

        default:
            throw EngineError("unknown cmd \"\(cmd)\"")
        }
    }

    func navReply(_ page: Page, _ r: NavResult, _ t: Date) async -> JSON {
        var d: JSON = ["url": page.web.url?.absoluteString ?? "", "title": page.web.title ?? "", "ms": ms(since: t)]
        if case .finished = r, (page.web.title ?? "").isEmpty,  // WKWebView.title can lag didFinish
           let title = try? await callJS(page.web, "return document.title;", world: engineWorld) as? String {
            d["title"] = title
        }
        if let s = page.mainStatus { d["status"] = s }
        switch r {
        case .finished: d["result"] = "finished"
        case .failed(let e): d["result"] = "failed"; d["error"] = e
        case .timeout: d["result"] = "timeout"
        }
        return d
    }

    /// takeSnapshot of the visible viewport → JPEG at `scale` pixels per CSS px.
    func snapshot(_ page: Page, scale: Double, quality: Double) async throws -> JSON {
        let t = Date()
        let size = page.web.bounds.size
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        let cfg = WKSnapshotConfiguration()
        cfg.rect = page.web.bounds
        cfg.snapshotWidth = NSNumber(value: Double(width) / Double(page.window.backingScaleFactor))
        let img = try await page.web.takeSnapshot(configuration: cfg)
        guard var cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw EngineError("snapshot has no bitmap") }
        if cg.width != width || cg.height != height {
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw EngineError("no bitmap context")
            }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = ctx.makeImage() else { throw EngineError("rescale failed") }
            cg = scaled
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw EngineError("no JPEG encoder") }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: max(0, min(100, quality)) / 100] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw EngineError("JPEG encode failed") }
        return ["jpeg": (out as Data).base64EncodedString(), "width": width, "height": height, "bytes": out.length, "ms": ms(since: t)]
    }
}

// MARK: - Main

@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // no Dock icon, no menu bar
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? JSON else {
                    emit(["id": NSNull(), "ok": false, "error": "request is not a JSON object"])
                    continue
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { Engine.shared.dispatch(obj) } }
            }
            DispatchQueue.main.async { exit(0) }  // stdin closed: the server is gone
        }
        StoreRegistry.cleanStale()
        DispatchQueue.main.async {
            emit(["event": "ready", "pid": Int(getpid()), "screenLocked": screenLocked()])
            diag("ready (pid \(getpid()), screen locked: \(screenLocked()))")
        }
        app.run()
    }
}
