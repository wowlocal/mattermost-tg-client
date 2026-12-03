import UIKit
import WebKit

/// The offscreen experiment (docs/relay-agent-offscreen.md, "Measurements"): where can a `WKWebView` live, not
/// presented, so that WebKit still treats its page as visible (timers, animation frames, lazy loading, layout) and its
/// snapshot shows the page? Launch with `RELAYLAB_PROBE=offscreen` (and `RELAYLAB_PROBE_URL`, the probe server's
/// page, `RELAYLAB_PROBE_MODES`, a comma list, default all). Each mode loads the probe page in a phone-sized web view
/// placed as the mode says, collects for `RELAYLAB_PROBE_SECONDS` (default 8), snapshots it the way the agent does
/// (`takeSnapshot`, after screen updates), checks that a programmatic focus in the page leaves a native text field
/// first responder, and posts the result (`/result`) and the picture (`/shot`) to the probe server.
@MainActor
final class LabOffscreenProbe {
    static let shared = LabOffscreenProbe()

    private var server = URL(string: "http://127.0.0.1:8871")!
    private var seconds: Double = 8.0
    private weak var window: UIWindow?
    private var extraWindow: UIWindow?
    private let field = UITextField()
    private var keyboardHeight: CGFloat = 0.0

    static let allModes = ["visible", "holder1pt", "full_alpha001_top", "full_alpha0_top", "behind_root", "behind_root_alpha001", "behind_root_alpha0", "offscreen_frame", "hidden", "detached", "window_below", "window_below_alpha0", "window_hidden", "reparent"]

    func start(in window: UIWindow) {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["RELAYLAB_PROBE_URL"], let url = URL(string: raw) {
            self.server = url
        }
        if let raw = env["RELAYLAB_PROBE_SECONDS"], let value = Double(raw) {
            self.seconds = value
        }
        let modes = env["RELAYLAB_PROBE_MODES"].map { $0.split(separator: ",").map(String.init) } ?? LabOffscreenProbe.allModes
        self.window = window
        NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self, weak window] note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window else { return }
            MainActor.assumeIsolated {
                self?.keyboardHeight = max(0.0, window.bounds.height - frame.minY)
            }
        }
        // The person's own text field (a chat composer stand-in): it must stay first responder while the agent's page
        // focuses its inputs.
        self.field.frame = CGRect(x: 16.0, y: 120.0, width: 200.0, height: 36.0)
        self.field.borderStyle = .roundedRect
        self.field.placeholder = "composer"
        self.field.accessibilityIdentifier = "probe-composer"
        window.addSubview(self.field)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for mode in modes {
                await self.run(mode)
            }
            await self.post(path: "result", body: try? JSONSerialization.data(withJSONObject: ["mode": "done"]))
        }
    }

    private func makeWebView(frame: CGRect) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = LabBrowserViewController.applicationNameForUserAgent
        configuration.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: frame, configuration: configuration)
        // As a browser's page (under its header, above its toolbar): the viewport is the web view's whole bounds, with
        // no safe-area inset (with one, the fixed bands and the snapshot disagree once the page scrolls).
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        return webView
    }

    private func makeWindow(level: UIWindow.Level, hidden: Bool, alpha: CGFloat) -> UIWindow? {
        guard let scene = self.window?.windowScene else {
            return nil
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = level
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        window.alpha = alpha
        window.isHidden = hidden
        self.extraWindow = window
        return window
    }

    /// Places the web view as `mode` says; returns a teardown.
    private func place(_ webView: WKWebView, mode: String) -> (() -> Void)? {
        guard let window = self.window else {
            return nil
        }
        let bounds = window.bounds
        switch mode {
        case "visible":
            window.addSubview(webView)
        case "holder1pt":
            // relay.browse's hidden page today (RelayAppNative): a 1 pt clipped holder, alpha 0.01, at the bottom.
            let holder = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
            holder.clipsToBounds = true
            holder.isUserInteractionEnabled = false
            holder.alpha = 0.01
            holder.addSubview(webView)
            window.insertSubview(holder, at: 0)
            return { holder.removeFromSuperview() }
        case "full_alpha001_top", "full_alpha0_top":
            let holder = UIView(frame: bounds)
            holder.isUserInteractionEnabled = false
            holder.alpha = mode == "full_alpha0_top" ? 0.0 : 0.01
            holder.addSubview(webView)
            window.addSubview(holder)
            return { holder.removeFromSuperview() }
        case "behind_root":
            // Full size, under the root view controller's opaque view.
            window.insertSubview(webView, at: 0)
            webView.isUserInteractionEnabled = false
        case "behind_root_alpha001", "behind_root_alpha0":
            // The stage the design picks: a full-size holder under the root view, near-zero (or zero) alpha, so a
            // presentation that uncovers the window's background (a scaled-down root) never shows the page.
            let holder = UIView(frame: bounds)
            holder.isUserInteractionEnabled = false
            holder.accessibilityElementsHidden = true
            holder.alpha = mode == "behind_root_alpha0" ? 0.0 : 0.01
            holder.addSubview(webView)
            window.insertSubview(holder, at: 0)
            return { holder.removeFromSuperview() }
        case "offscreen_frame":
            webView.frame = bounds.offsetBy(dx: bounds.width + 100.0, dy: 0.0)
            webView.isUserInteractionEnabled = false
            window.addSubview(webView)
        case "hidden":
            webView.isHidden = true
            window.addSubview(webView)
        case "detached":
            return {}
        case "window_below", "window_below_alpha0", "reparent":
            guard let below = self.makeWindow(level: UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1.0), hidden: false, alpha: mode == "window_below_alpha0" ? 0.0 : 1.0) else {
                return nil
            }
            below.rootViewController?.view.addSubview(webView)
            webView.frame = below.bounds
            return { [weak self] in
                below.isHidden = true
                self?.extraWindow = nil
            }
        case "window_hidden":
            guard let hiddenWindow = self.makeWindow(level: .normal, hidden: true, alpha: 1.0) else {
                return nil
            }
            hiddenWindow.rootViewController?.view.addSubview(webView)
            webView.frame = hiddenWindow.bounds
            return { [weak self] in
                self?.extraWindow = nil
            }
        default:
            return nil
        }
        return { webView.removeFromSuperview() }
    }

    private func run(_ mode: String) async {
        guard let window = self.window else {
            return
        }
        // RELAYLAB_PROBE_COMPOSER=0: no first responder (and no keyboard) during the run; `mid`: the composer takes
        // the keyboard halfway through each mode (the keyboard appears while the page is where the mode put it);
        // default: first responder from the start.
        let composer = ProcessInfo.processInfo.environment["RELAYLAB_PROBE_COMPOSER"] ?? "1"
        self.field.resignFirstResponder()
        if composer == "1" {
            self.field.becomeFirstResponder()
        }
        let webView = self.makeWebView(frame: window.bounds)
        guard let teardown = self.place(webView, mode: mode) else {
            return
        }
        let started = Date()
        var url = URLComponents(url: self.server.appendingPathComponent("probe"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "mode", value: mode)]
        webView.load(URLRequest(url: url.url!))
        var phases: [[String: Any]] = []
        if mode == "reparent" {
            // Offscreen (a window below), then shown on top of the app as a browser would show it, then offscreen again.
            try? await Task.sleep(nanoseconds: UInt64(self.seconds / 2.0 * 1e9))
            phases.append(await self.collect(webView, phase: "offscreen-1", name: "reparent-1"))
            let holder = webView.superview
            webView.removeFromSuperview()
            webView.frame = window.bounds
            window.addSubview(webView)
            try? await Task.sleep(nanoseconds: UInt64(self.seconds / 2.0 * 1e9))
            phases.append(await self.collect(webView, phase: "shown", name: "reparent-2"))
            webView.removeFromSuperview()
            holder?.addSubview(webView)
            webView.frame = holder?.bounds ?? window.bounds
            try? await Task.sleep(nanoseconds: UInt64(self.seconds / 2.0 * 1e9))
            phases.append(await self.collect(webView, phase: "offscreen-2", name: "reparent-3"))
        } else if composer == "mid" {
            try? await Task.sleep(nanoseconds: UInt64(self.seconds / 2.0 * 1e9))
            phases.append(await self.collect(webView, phase: "before-keyboard", name: mode + "-before-keyboard"))
            self.field.becomeFirstResponder()
            try? await Task.sleep(nanoseconds: UInt64(self.seconds / 2.0 * 1e9))
        } else {
            try? await Task.sleep(nanoseconds: UInt64(self.seconds * 1e9))
        }
        var result = await self.collect(webView, phase: "end", name: mode)
        result["keyboardHeight"] = self.keyboardHeight
        result["mode"] = mode
        result["wall_s"] = Date().timeIntervalSince(started)
        if !phases.isEmpty {
            result["phases"] = phases
        }
        // A programmatic focus and typing in the page (what the agent's `type` does): does the native field stay
        // first responder (the person keeps typing in the chat)?
        let focus = try? await webView.callAsyncJavaScript("const i = document.getElementById('inp'); i.focus(); i.value = 'agent typed'; i.dispatchEvent(new Event('input', {bubbles: true})); return document.activeElement === i", arguments: [:], in: nil, contentWorld: .page)
        try? await Task.sleep(nanoseconds: 400_000_000)
        result["pageFocused"] = focus as? Bool ?? NSNull()
        result["composerStillFirstResponder"] = self.field.isFirstResponder
        await self.post(path: "result", body: try? JSONSerialization.data(withJSONObject: result))
        teardown()
        webView.removeFromSuperview()
        try? await Task.sleep(nanoseconds: 500_000_000)
    }

    private func collect(_ webView: WKWebView, phase: String, name: String) async -> [String: Any] {
        var result: [String: Any] = ["phase": phase]
        let page = try? await webView.callAsyncJavaScript("return window.__probe ? window.__probe.collect() : null", arguments: [:], in: nil, contentWorld: .page)
        result["page"] = page ?? NSNull()
        let snapStart = Date()
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let image: UIImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        result["snapshot_ms"] = Int(Date().timeIntervalSince(snapStart) * 1000.0)
        if let image, let analysis = LabOffscreenProbe.analyze(image, topInset: webView.scrollView.adjustedContentInset.top) {
            result["snapshot"] = analysis
            await self.post(path: "shot?name=\(name)", body: image.pngData())
        } else {
            result["snapshot"] = NSNull()
        }
        return result
    }

    /// The probe page paints four fixed bands, a quarter of the viewport each; 3 s after its load it swaps their
    /// colours (yellow, blue, green, red from the top) and 4 s after it scrolls a 100 px purple block to the middle,
    /// wherever the mode put the web view (as an agent's click and scroll change a page nobody looks at). The picture
    /// is right when each band shows its swapped colour, the middle is purple, and it is mostly those colours.
    /// Samples are taken in the page's viewport (below the web view's top safe-area inset).
    static func analyze(_ image: UIImage, topInset: CGFloat) -> [String: Any]? {
        guard let cg = image.cgImage else {
            return nil
        }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return [Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3])]
        }
        let swapped: [[Int]] = [[255, 255, 0], [0, 0, 255], [0, 255, 0], [255, 0, 0]]
        let original: [[Int]] = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0]]
        let purple = [128, 0, 255]
        func close(_ a: [Int], _ b: [Int]) -> Bool {
            return abs(a[0] - b[0]) < 40 && abs(a[1] - b[1]) < 40 && abs(a[2] - b[2]) < 40 && a[3] > 200
        }
        let scale = Double(height) / Double(max(image.size.height, 1))
        let top = Double(topInset) * scale
        let viewport = Double(height) - top
        var bands: [String] = []
        var samples: [[Int]] = []
        // Clear of the spinner (top right), the page's elements (left) and the purple block (the middle).
        let rows = [0.12, 0.35, 0.65, 0.88]
        for index in 0 ..< 4 {
            let sample = rgb(width * 3 / 4, Int(top + viewport * rows[index]))
            samples.append(sample)
            bands.append(close(sample, swapped[index]) ? "swapped" : close(sample, original[index]) ? "original" : "wrong")
        }
        let middle = rgb(width / 2, Int(top + viewport / 2.0))
        var matching = 0, total = 0
        var y = Int(top)
        while y < height {
            var x = 0
            while x < width {
                let p = rgb(x, y)
                total += 1
                if swapped.contains(where: { close(p, $0) }) || close(p, purple) {
                    matching += 1
                }
                x += 7
            }
            y += 7
        }
        let fraction = Double(matching) / Double(max(total, 1))
        let right = bands.allSatisfy { $0 == "swapped" } && close(middle, purple)
        return ["px": [width, height], "points": [Int(image.size.width), Int(image.size.height)], "bands": bands, "samples": samples, "middle": middle, "middlePurple": close(middle, purple), "fraction": (fraction * 100).rounded() / 100, "right": right]
    }

    private func post(path: String, body: Data?) async {
        guard let body, let url = URL(string: path, relativeTo: self.server) else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        _ = try? await URLSession.shared.data(for: request)
    }
}
