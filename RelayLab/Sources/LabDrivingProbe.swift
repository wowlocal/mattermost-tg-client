import UIKit
import WebKit
import RelayAgentBrowser

/// The driving eval on iOS (docs/relay-agent-driving.md, "Eval"): the macOS harness's run, on the simulator's WebKit
/// with the app's own `AgentPage`. Launch with `RELAYLAB_PROBE=driving` and `RELAYLAB_PROBE_URL` (the eval's
/// `probe-server.py`). It fetches `/corpus` (entries as in `corpus.json`, and the reference scripts), loads each page in a
/// phone-sized web view under the root view (as the offscreen stage holds an agent page), takes the reference in the
/// page world and the agent's observation through `AgentPage.observe(forAgent:)`, maps one onto the other in the agent's
/// world, runs the entry's `actions` script there if any, and posts `/result/<id>` in the harness's record format
/// (`score.py` reads both) and `/shot/<id>` (`AgentPage.screenshotForAgent`, with marks).
@MainActor
final class LabDrivingProbe {
    static let shared = LabDrivingProbe()

    private var server = URL(string: "http://127.0.0.1:8918")!
    private weak var window: UIWindow?

    func start(in window: UIWindow) {
        if let raw = ProcessInfo.processInfo.environment["RELAYLAB_PROBE_URL"], let url = URL(string: raw) {
            self.server = url
        }
        self.window = window
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let data = await self.get("corpus"), let setup = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = setup["entries"] as? [[String: Any]], let hook = setup["hook"] as? String,
                  let collect = setup["collect"] as? String, let annotate = setup["annotate"] as? String else {
                await self.post("result/_error", Data("{\"error\":\"no corpus\"}".utf8))
                return
            }
            for entry in entries {
                await self.run(entry, hook: hook, collect: collect, annotate: annotate)
            }
            await self.post("result/_done", Data("{}".utf8))
        }
    }

    private func run(_ entry: [String: Any], hook: String, collect: String, annotate: String) async {
        guard let id = entry["id"] as? String, let raw = entry["url"] as? String, let url = URL(string: raw), let window = self.window else {
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.applicationNameForUserAgent = LabBrowserViewController.applicationNameForUserAgent
        configuration.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        let webView = WKWebView(frame: window.bounds, configuration: configuration)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = false
        window.insertSubview(webView, at: 0)
        defer { webView.removeFromSuperview() }
        let page = AgentPage(webView: webView)
        let started = Date()
        await page.load(url, timeout: 25.0)
        try? await Task.sleep(nanoseconds: UInt64((1.0 + ((entry["wait"] as? NSNumber)?.doubleValue ?? 0)) * 1_000_000_000))
        var record: [String: Any] = ["id": id, "url": raw, "category": entry["category"] as? String ?? "", "device": "ios-simulator"]
        if let pre = entry["pre"] as? String {
            record["pre"] = (try? await webView.evaluateJavaScript(pre, in: nil, contentWorld: .page)) ?? NSNull()
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        record["finalURL"] = webView.url?.absoluteString ?? ""
        record["loadSeconds"] = Date().timeIntervalSince(started)
        if let gt = (try? await webView.evaluateJavaScript(collect, in: nil, contentWorld: .page)) as? String {
            record["gt"] = (try? JSONSerialization.jsonObject(with: Data(gt.utf8))) ?? NSNull()
        }
        let world = WKContentWorld.world(name: "relay-agent")
        let t = Date()
        let snapshot = await page.observe(forAgent: true)
        let ms = Date().timeIntervalSince(t) * 1000.0
        // The raw snapshot again for the record (the same numbering: nothing changed in between), as the harness keeps it.
        var driver: [String: Any] = ["ms": ms]
        let refs = snapshot.elements.map(\.ref)
        if let raw = (try? await webView.evaluateJavaScript("JSON.stringify(window.__gepetto.snapshot({viewportOnly:true,maxElements:80,textMax:2000,includeText:true,forAgent:true}))", in: nil, contentWorld: world)) as? String {
            driver["snapshot"] = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) ?? NSNull()
        }
        if let rawSnapshot = driver["snapshot"] as? [String: Any], let elements = rawSnapshot["elements"] as? [[String: Any]] {
            let current = elements.compactMap { $0["ref"] as? String }
            let refsJSON = String(data: (try? JSONSerialization.data(withJSONObject: current)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
            if let m = (try? await webView.evaluateJavaScript("\(annotate)(\(refsJSON))", in: nil, contentWorld: world)) as? String {
                driver["map"] = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) ?? NSNull()
            }
        }
        driver["observation"] = snapshot.modelDescription(maxTextChars: 1500, maxElements: 60, previousRefs: nil)
        // The marked screenshot right after the observation its marks come from (as the executor takes it), before
        // anything below scrolls the page.
        let fresh = await page.observe(forAgent: true)
        if let shot = await page.screenshotForAgent(marks: fresh.elements) {
            await self.post("shot/\(id)", shot.jpeg)
        }
        driver["firstRefs"] = refs.count
        if let actions = entry["actions"] as? String {
            record["actions"] = ((try? await webView.evaluateJavaScript(actions, in: nil, contentWorld: world)) as? String).flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8))
            } ?? NSNull()
        }
        record["drivers"] = ["device": driver]
        if entry["calibrate"] as? Bool == true {
            record["calibration"] = await self.calibrate(page: page, webView: webView, entry: entry)
        }
        record["totalSeconds"] = Date().timeIntervalSince(started)
        await self.post("result/\(id)", (try? JSONSerialization.data(withJSONObject: record)) ?? Data())
    }

    /// tap_at's coordinates, end to end (docs/relay-agent-driving.md, "Coordinates"): optionally scroll and zoom the
    /// page as a person would, take the agent's screenshot, find each coloured square in the JPEG, tap its centre with
    /// `AgentPage.tapAt` (the executor's path, with the screenshot's mapping), and read which square the page saw.
    private func calibrate(page: AgentPage, webView: WKWebView, entry: [String: Any]) async -> [String: Any] {
        var out: [String: Any] = [:]
        if let zoom = (entry["zoom"] as? NSNumber)?.doubleValue {
            webView.scrollView.setZoomScale(CGFloat(zoom) * webView.scrollView.minimumZoomScale, animated: false)
        }
        if let y = (entry["scrollY"] as? NSNumber)?.doubleValue {
            _ = try? await webView.evaluateJavaScript("window.scrollTo(0, \(y)); true", in: nil, contentWorld: .page)
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard let shot = await page.screenshotForAgent(), let image = UIImage(data: shot.jpeg)?.cgImage else {
            return ["error": "no screenshot"]
        }
        out["image"] = [shot.width, shot.height]
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ["error": "no context"]
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let colors: [(String, (Int, Int, Int))] = [("red", (255, 0, 0)), ("green", (0, 255, 0)), ("blue", (0, 0, 255))]
        var taps: [[String: Any]] = []
        for (name, rgb) in colors {
            // Every pixel close to the colour; the centroid of each blob (split by a 40 px gap in y) is a square.
            var points: [(Int, Int)] = []
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let i = (y * width + x) * 4
                    let d = abs(Int(pixels[i]) - rgb.0) + abs(Int(pixels[i + 1]) - rgb.1) + abs(Int(pixels[i + 2]) - rgb.2)
                    if d < 90 { points.append((x, y)) }
                }
            }
            var blobs: [[(Int, Int)]] = []
            for p in points.sorted(by: { $0.1 < $1.1 }) {
                if let last = blobs.last?.last, p.1 - last.1 <= 40 { blobs[blobs.count - 1].append(p) } else { blobs.append([p]) }
            }
            for blob in blobs where blob.count >= 9 {
                let cx = Double(blob.map(\.0).reduce(0, +)) / Double(blob.count) + 0.5
                let cy = Double(blob.map(\.1).reduce(0, +)) / Double(blob.count) + 0.5
                _ = try? await webView.evaluateJavaScript("window.__hits = []; true", in: nil, contentWorld: .page)
                // The screenshot's own mapping; the state is taken again before each tap, since each tap counts as an
                // action and makes the screenshot stale for the next (what is calibrated here is the mapping).
                guard let state = await page.viewState() else { continue }
                let binding = AgentPage.ScreenshotBinding(width: shot.width, height: shot.height, origin: shot.origin, scaleX: shot.scaleX,
                                                          scaleY: shot.scaleY, state: state)
                let r = await page.tapAt(x: cx, y: cy, shot: binding)
                try? await Task.sleep(nanoseconds: 150_000_000)
                let hits = (try? await webView.evaluateJavaScript("window.__hits.join(',')", in: nil, contentWorld: .page)) as? String ?? ""
                taps.append(["color": name, "x": cx, "y": cy, "pixels": blob.count, "tapOk": r.ok, "what": r.what, "code": r.code ?? "",
                             "pageSaw": hits, "reached": hits.hasPrefix(name)])
            }
        }
        out["taps"] = taps
        let viewport = (try? await webView.evaluateJavaScript("JSON.stringify({w: innerWidth, h: innerHeight, vv: window.visualViewport ? [visualViewport.offsetLeft, visualViewport.offsetTop, visualViewport.width, visualViewport.height, visualViewport.scale] : null, sy: scrollY})", in: nil, contentWorld: .page)) as? String
        out["viewport"] = viewport ?? ""
        out["zoomScale"] = Double(webView.scrollView.zoomScale)
        return out
    }

    private func get(_ path: String) async -> Data? {
        return try? await URLSession.shared.data(from: self.server.appendingPathComponent(path)).0
    }

    private func post(_ path: String, _ body: Data) async {
        var request = URLRequest(url: self.server.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = body
        _ = try? await URLSession.shared.data(for: request)
    }
}
