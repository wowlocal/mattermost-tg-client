// The snapshot eval's browser (docs/relay-agent-driving.md, "Eval"): macOS WKWebView at a phone's size and user agent,
// running the app's own page script (extract_js.py) in isolated content worlds exactly as AgentPage does, beside a
// page-world reference (gt-hook.js, gt-collect.js). Several driver versions run on the SAME loaded page, each in its
// own world, so a before/after comparison is never confounded by the site changing between runs.
//
//   harness run --corpus corpus.json --driver before=before.js --driver after=after.js --out DIR [--only id,id]
//               [--concurrency 4] [--settle 1.0]
//   harness draw IN.png BOXES.json OUT.png          (BOXES: [{x,y,w,h,color:"#rrggbb",label}], CSS px)
//
// Writes DIR/<id>.json (reference, each driver's raw snapshot, its element→reference map, timings) and DIR/<id>.png.
import AppKit
import Foundation
import WebKit

let viewport = CGSize(width: 390, height: 844)
let iPhoneUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1"
let here = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(2) }
func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

struct Entry: Decodable { let id: String; let url: String; let category: String; let wait: Double?; let pre: String? }

@MainActor
final class Loader: NSObject, WKNavigationDelegate {
    var finished = false
    var failed: String?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed = error.localizedDescription; finished = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed = error.localizedDescription; finished = true }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Never leave the page for another app (itms-apps:, intent:, ...).
        if let s = action.request.url?.scheme, s != "http", s != "https", s != "about", s != "data", s != "blob" { return .cancel }
        return .allow
    }
}

@MainActor
func evaluate(_ web: WKWebView, _ js: String, world: WKContentWorld) async -> Any? {
    await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
        var done = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if !done { done = true; c.resume(returning: nil) } }
        web.evaluateJavaScript(js, in: nil, in: world) { r in
            if done { return }
            done = true
            switch r {
            case .success(let v): c.resume(returning: v is NSNull ? nil : v)
            case .failure(let e):
                let info = (e as NSError).userInfo
                log("  js error [\(js.prefix(40).replacingOccurrences(of: "\n", with: " "))]: \(info["WKJavaScriptExceptionMessage"] ?? e.localizedDescription) line \(info["WKJavaScriptExceptionLineNumber"] ?? "?")")
                c.resume(returning: nil)
            }
        }
    }
}

func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

@MainActor
func runOne(_ e: Entry, drivers: [(String, String)], hook: String, collect: String, annotate: String, out: URL, settle: Double, actions: String?) async {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    let web = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
    web.customUserAgent = iPhoneUA
    // On screen (behind everything) so WebKit does not throttle timers and animation frames of a hidden view.
    let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: viewport.width, height: viewport.height), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = web
    window.isReleasedWhenClosed = false
    window.orderBack(nil)
    let loader = Loader()
    web.navigationDelegate = loader
    let started = Date()
    var record: [String: Any] = ["id": e.id, "url": e.url, "category": e.category]
    guard let url = URL(string: e.url) else { return }
    web.load(URLRequest(url: url))
    // Loaded: didFinish, or a document that is interactive (pages with long polls never finish), at most 25 s.
    let ready = WKContentWorld.world(name: "eval-probe")
    while !loader.finished, Date().timeIntervalSince(started) < 25 {
        await sleep(0.25)
        if Date().timeIntervalSince(started) > 3, let state = await evaluate(web, "document.readyState", world: ready) as? String, state == "complete" || (state == "interactive" && Date().timeIntervalSince(started) > 8) { break }
    }
    // Settle: the DOM quiet for 700 ms (at most 10 s more), then the entry's extra wait.
    let probe = WKContentWorld.world(name: "eval-probe")
        let settleStart = Date()
    while Date().timeIntervalSince(settleStart) < 10 {
        let quiet = "(function () { if (!window.__q) { window.__q = { t: performance.now() }; new MutationObserver(function () { window.__q.t = performance.now(); }).observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true }); } return performance.now() - window.__q.t; })()"
        if let q = await evaluate(web, quiet, world: probe) as? Double, q > 700 { break }
        await sleep(0.2)
    }
    await sleep(settle + (e.wait ?? 0))
    if let pre = e.pre {
        // An open state: a tap the eval makes in the page world (a menu, a listbox, a calendar), then a moment.
        record["pre"] = await evaluate(web, pre, world: .page) ?? NSNull()
        await sleep(1.2)
    }
    record["loadSeconds"] = Date().timeIntervalSince(started)
    record["finalURL"] = web.url?.absoluteString ?? ""
    record["loadError"] = loader.failed ?? NSNull()
    let t0 = Date()
    if let gt = await evaluate(web, collect, world: .page) as? String { record["gt"] = (try? JSONSerialization.jsonObject(with: Data(gt.utf8))) ?? NSNull() }
    record["gtMs"] = Date().timeIntervalSince(t0) * 1000
    var variants: [String: Any] = [:]
    // Alternate which driver goes first (a stable choice per entry), so neither always meets a page the other
    // already touched (refs, hover styles).
    let firstGoesFirst = e.id.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 2 == 0
    // The worlds are kept for the whole run: WebKit drops a world's state once nothing holds its WKContentWorld.
    var worlds: [String: WKContentWorld] = [:]
    for (name, js) in (firstGoesFirst ? drivers : drivers.reversed()) {
        let world = WKContentWorld.world(name: "relay-agent-\(name)")
        worlds[name] = world
        _ = await evaluate(web, js, world: world)
        let opts = "{\"viewportOnly\":true,\"maxElements\":80,\"textMax\":2000,\"includeText\":true,\"forAgent\":true}"
        let t = Date()
        let snap = await evaluate(web, "JSON.stringify(window.__gepetto.snapshot(\(opts)))", world: world) as? String
        let ms = Date().timeIntervalSince(t) * 1000
        var v: [String: Any] = ["ms": ms]
        v["observeVersion"] = await evaluate(web, "window.__gepetto.observe || 0", world: world) ?? 0
        if let snap, let obj = try? JSONSerialization.jsonObject(with: Data(snap.utf8)) as? [String: Any] {
            v["snapshot"] = obj
            let refs = (obj["elements"] as? [[String: Any]] ?? []).compactMap { $0["ref"] as? String }
            let refsJSON = String(data: try! JSONSerialization.data(withJSONObject: refs), encoding: .utf8)!
            if let m = await evaluate(web, "\(annotate)(\(refsJSON))", world: world) as? String {
                v["map"] = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) ?? NSNull()
            }
            // Optional extras a driver version may offer (the after version's scroll-area and off-screen notes).
            if let extra = await evaluate(web, "window.__gepetto.evalExtras ? JSON.stringify(window.__gepetto.evalExtras()) : null", world: world) as? String {
                v["extras"] = (try? JSONSerialization.jsonObject(with: Data(extra.utf8))) ?? NSNull()
            }
        } else {
            v["error"] = "no snapshot"
        }
        variants[name] = v
    }
    record["drivers"] = variants
    // The reference again, after the drivers: a page that changed meanwhile (a consent dialog, a carousel) makes a
    // before/after difference that is not the drivers'; score.py reports such pages as unstable.
    let again = collect.replacingOccurrences(of: "'g' + (nextId++)", with: "'h' + (nextId++)")
    if let gt2 = await evaluate(web, again, world: .page) as? String, let obj = try? JSONSerialization.jsonObject(with: Data(gt2.utf8)) as? [String: Any] {
        record["gt2Targets"] = (obj["elements"] as? [[String: Any]] ?? []).filter { $0["target"] as? Bool == true }.compactMap { $0["box"] }
    }
    if let actions, let last = drivers.last {
        // Taps through the last driver (fixtures): by index, or at a point when nothing is listed.
        if let world = worlds[last.0], let r = await evaluate(web, actions, world: world) as? String {
            record["actions"] = (try? JSONSerialization.jsonObject(with: Data(r.utf8))) ?? NSNull()
        }
    }
    let shotConfig = WKSnapshotConfiguration()
    shotConfig.afterScreenUpdates = true
    let image: NSImage? = await withCheckedContinuation { c in web.takeSnapshot(with: shotConfig) { img, _ in c.resume(returning: img) } }
    if let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: out.appendingPathComponent("\(e.id).png"))
        record["shotScale"] = Double(rep.pixelsWide) / viewport.width
    }
    record["totalSeconds"] = Date().timeIntervalSince(started)
    if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: out.appendingPathComponent("\(e.id).json"))
    }
    web.stopLoading()
    window.orderOut(nil)
    window.contentView = nil
}

@MainActor
func run(_ args: [String]) async {
    var corpus = "", outDir = "", only: Set<String> = [], concurrency = 4, settle = 1.0, actions: String? = nil
    var drivers: [(String, String)] = []
    var i = 0
    while i < args.count {
        let a = args[i], v = i + 1 < args.count ? args[i + 1] : ""
        switch a {
        case "--corpus": corpus = v; i += 2
        case "--out": outDir = v; i += 2
        case "--only": only = Set(v.split(separator: ",").map(String.init)); i += 2
        case "--concurrency": concurrency = Int(v) ?? 4; i += 2
        case "--settle": settle = Double(v) ?? 1.0; i += 2
        case "--actions": actions = try? String(contentsOfFile: v, encoding: .utf8); i += 2
        case "--driver":
            let parts = v.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let js = try? String(contentsOfFile: parts[1], encoding: .utf8) else { fail("bad --driver \(v)") }
            drivers.append((parts[0], js)); i += 2
        default: fail("unknown option \(a)")
        }
    }
    guard let data = FileManager.default.contents(atPath: corpus), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { fail("cannot read corpus \(corpus)") }
    let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    func file(_ n: String) -> String {
        for base in [dir, URL(fileURLWithPath: FileManager.default.currentDirectoryPath)] {
            if let s = try? String(contentsOf: base.appendingPathComponent(n), encoding: .utf8) { return s }
        }
        fail("missing \(n)")
    }
    let hook = file("gt-hook.js"), collect = file("gt-collect.js"), annotate = file("annotate.js")
    let out = URL(fileURLWithPath: outDir)
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let todo = entries.filter { only.isEmpty || only.contains($0.id) || only.contains($0.category) }
    var next = 0, running = 0
    await withTaskGroup(of: Void.self) { group in
        while next < todo.count || running > 0 {
            while running < concurrency, next < todo.count {
                let e = todo[next]; next += 1; running += 1
                group.addTask { @MainActor in
                    let t = Date()
                    await runOne(e, drivers: drivers, hook: hook, collect: collect, annotate: annotate, out: out, settle: settle, actions: actions)
                    log(String(format: "%@ %.1fs", e.id, Date().timeIntervalSince(t)))
                }
            }
            await group.next()
            running -= 1
        }
    }
}

func draw(_ args: [String]) {
    guard args.count == 3, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[0]) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil), let boxesData = FileManager.default.contents(atPath: args[1]),
          let boxes = try? JSONSerialization.jsonObject(with: boxesData) as? [[String: Any]] else { fail("draw IN.png BOXES.json OUT.png") }
    let w = image.width, h = image.height
    let scale = CGFloat(w) / viewport.width
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("no context") }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    for b in boxes {
        func n(_ k: String) -> CGFloat { CGFloat((b[k] as? NSNumber)?.doubleValue ?? 0) }
        let r = CGRect(x: n("x") * scale, y: CGFloat(h) - (n("y") + n("h")) * scale, width: n("w") * scale, height: n("h") * scale)
        let v = Int((b["color"] as? String ?? "#ff0000").dropFirst(), radix: 16) ?? 0xff0000
        ctx.setStrokeColor(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        ctx.setLineWidth(max(2, scale))
        ctx.stroke(r.insetBy(dx: 1, dy: 1))
    }
    guard let outImage = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, "public.png" as CFString, 1, nil) else { fail("no output") }
    CGImageDestinationAddImage(dest, outImage, nil)
    CGImageDestinationFinalize(dest)
}

@main
struct Harness {
    static func main() {
        let argv = Array(CommandLine.arguments.dropFirst())
        guard let mode = argv.first else { fail("harness run|draw ...") }
        if mode == "draw" { draw(Array(argv.dropFirst())); exit(0) }
        guard mode == "run" else { fail("harness run|draw ...") }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await run(Array(argv.dropFirst()))
            exit(0)
        }
        app.run()
    }
}
