import Foundation
import UIKit
import WebKit

/// A bot's offscreen look at what it made (docs/relay-widget-snapshot.md): an app's widget, an app's page or a chat
/// widget, rendered where nobody sees it (the widget host's holder, alpha 0.01 at the bottom of the window, or no view
/// at all for Telegram's runtime) and returned as one picture with the render's report. Nothing is shown, nothing
/// takes focus, and the person's own tiles and app screens are never touched: every shot is a fresh page.
public struct RelayOffscreenShot {
    public var image: UIImage?
    /// The size the picture stands for, in points (the tile, the bubble, the page).
    public var size: CGSize
    public var report: [String: Any]

    public init(image: UIImage?, size: CGSize, report: [String: Any]) {
        self.image = image
        self.size = size
        self.report = report
    }
}

public enum RelaySnapshotSheet {
    /// What each picture sits on, as the person sees it.
    public enum Card {
        /// The Apps tab's glass, with the tile's corner radius.
        case glass(CGFloat)
        /// A chat bubble of this fill.
        case bubble(UIColor)
        /// A phone screen.
        case phone
    }

    public struct Cell {
        public var image: UIImage?
        public var size: CGSize
        public var label: String
        public var card: Card

        public init(image: UIImage?, size: CGSize, label: String, card: Card) {
            self.image = image
            self.size = size
            self.label = label
            self.card = card
        }
    }

    public struct Column {
        public var dark: Bool
        public var cells: [Cell]

        public init(dark: Bool, cells: [Cell]) {
            self.dark = dark
            self.cells = cells
        }
    }

    static let pad: CGFloat = 16.0
    static let titleHeight: CGFloat = 26.0
    static let labelHeight: CGFloat = 24.0

    /// The sheet's size in points: a column per theme, cells stacked with their labels.
    public static func canvasSize(_ columns: [Column]) -> CGSize {
        let widths = columns.map { ($0.cells.map(\.size.width).max() ?? 100.0) + pad * 2.0 }
        let heights = columns.map { column in column.cells.reduce(pad + titleHeight) { $0 + $1.size.height + labelHeight + pad / 2.0 } + pad / 2.0 }
        return CGSize(width: ceil(widths.reduce(0.0, +)), height: ceil(heights.max() ?? 100.0))
    }

    /// The scale that keeps the sheet's long edge at most `maxPixels`, and at most `maxScale`.
    public static func scale(for canvas: CGSize, maxPixels: CGFloat, maxScale: CGFloat) -> CGFloat {
        let long = max(canvas.width, canvas.height, 1.0)
        return max(0.5, min(maxScale, floor(maxPixels / long * 4.0) / 4.0))
    }

    /// One PNG: the columns side by side over Relay-like backdrops (light and dark), each picture on its card with its
    /// label; the long edge at most `maxPixels`.
    public static func compose(_ columns: [Column], maxPixels: CGFloat = 1800.0, maxScale: CGFloat = 2.0) -> (png: Data, pixels: CGSize)? {
        guard !columns.isEmpty else {
            return nil
        }
        let canvas = RelaySnapshotSheet.canvasSize(columns)
        let format = UIGraphicsImageRendererFormat()
        format.scale = RelaySnapshotSheet.scale(for: canvas, maxPixels: maxPixels, maxScale: maxScale)
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
            var x: CGFloat = 0.0
            for column in columns {
                let width = (column.cells.map(\.size.width).max() ?? 100.0) + pad * 2.0
                let rect = CGRect(x: x, y: 0.0, width: width, height: canvas.height)
                x += width
                let colors = column.dark
                    ? [UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1.0), UIColor(red: 0.20, green: 0.10, blue: 0.24, alpha: 1.0)]
                    : [UIColor(red: 0.86, green: 0.92, blue: 1.0, alpha: 1.0), UIColor(red: 0.98, green: 0.88, blue: 0.93, alpha: 1.0)]
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: [0.0, 1.0]) {
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: rect)
                    context.cgContext.drawLinearGradient(gradient, start: rect.origin, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
                    context.cgContext.restoreGState()
                }
                let ink = column.dark ? UIColor(white: 0.88, alpha: 1.0) : UIColor(white: 0.15, alpha: 1.0)
                ((column.dark ? "Dark" : "Light") as NSString).draw(at: CGPoint(x: rect.minX + pad, y: 6.0), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 13.0), .foregroundColor: ink])
                var y = pad + titleHeight - 8.0
                for cell in column.cells {
                    let frame = CGRect(origin: CGPoint(x: rect.minX + pad, y: y), size: cell.size)
                    let path: UIBezierPath
                    switch cell.card {
                    case let .glass(radius):
                        path = UIBezierPath(roundedRect: frame, cornerRadius: radius)
                        (column.dark ? UIColor(white: 1.0, alpha: 0.10) : UIColor(white: 1.0, alpha: 0.55)).setFill()
                        path.fill()
                        (column.dark ? UIColor(white: 1.0, alpha: 0.18) : UIColor(white: 0.0, alpha: 0.08)).setStroke()
                        path.lineWidth = 0.5
                        path.stroke()
                    case let .bubble(fill):
                        path = UIBezierPath(roundedRect: frame, cornerRadius: 16.0)
                        fill.setFill()
                        path.fill()
                    case .phone:
                        path = UIBezierPath(roundedRect: frame, cornerRadius: 18.0)
                        UIColor(white: 0.0, alpha: 0.25).setStroke()
                        path.lineWidth = 1.0
                        path.stroke()
                    }
                    if let picture = cell.image {
                        context.cgContext.saveGState()
                        path.addClip()
                        picture.draw(in: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: frame.width * picture.size.height / max(1.0, picture.size.width))))
                        context.cgContext.restoreGState()
                    } else {
                        ("not rendered" as NSString).draw(at: CGPoint(x: frame.minX + 10.0, y: frame.minY + 10.0), withAttributes: [.font: UIFont.systemFont(ofSize: 12.0), .foregroundColor: ink])
                    }
                    (cell.label as NSString).draw(at: CGPoint(x: frame.minX, y: frame.maxY + 5.0), withAttributes: [.font: UIFont.systemFont(ofSize: 12.0, weight: .medium), .foregroundColor: ink])
                    y += cell.size.height + labelHeight + pad / 2.0
                }
            }
        }
        guard let png = image.pngData() else {
            return nil
        }
        return (png, CGSize(width: canvas.width * format.scale, height: canvas.height * format.scale))
    }

    /// The picture is one flat colour (all transparent included): nothing was painted, or only a background.
    public static func looksBlank(_ image: UIImage?) -> Bool {
        guard let cgImage = image?.cgImage else {
            return true
        }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else {
            return true
        }
        for channel in 0 ..< 4 {
            var low: UInt8 = 255
            var high: UInt8 = 0
            for index in stride(from: channel, to: pixels.count, by: 4) {
                low = min(low, pixels[index])
                high = max(high, pixels[index])
            }
            if Int(high) - Int(low) > 6 {
                return false
            }
        }
        return true
    }

    /// Nothing, or next to nothing, was painted: one flat colour (`looksBlank`), or fewer than 1 % of a 24 × 24 sample
    /// with any ink (alpha over 24). The drawer's only check on a picture.
    public static func looksNearlyBlank(_ image: UIImage?) -> Bool {
        guard let image else {
            return true
        }
        if RelaySnapshotSheet.looksBlank(image) {
            return true
        }
        guard let pixels = RelaySnapshotSheet.sample(image) else {
            return true
        }
        var inked = 0
        for index in stride(from: 3, to: pixels.count, by: 4) where pixels[index] > 24 {
            inked += 1
        }
        return Double(inked) / Double(pixels.count / 4) < 0.01
    }

    /// How many captures a snapshot takes (the last one is kept): two right after the device switched the app's
    /// version (its first render then came out with a band of stale tiles over the top on the simulator,
    /// 2026-12-05), else one. Every capture waits `settleBeforeCapture` first.
    public static func captures(versionSwitched: Bool) -> Int {
        return versionSwitched ? 2 : 1
    }

    /// The wait before each capture: two animation frames and 150 ms, so WebKit has committed the page's layers.
    public static let settleBeforeCapture: TimeInterval = 0.15

    /// Two animation frames, then `settleBeforeCapture`, then `takeSnapshot`; `count` times, the last kept.
    @MainActor
    /// Captures until two in a row agree (a 24 × 24 sample), at most `maxCount`: WebKit's first composite of a page
    /// that was just laid out can still hold tiles drawn at the wrong scale (a smeared, low-resolution band) or not
    /// drawn yet. Returns the agreeing capture, or nil when none agreed.
    public static func captureStable(_ webView: WKWebView, maxCount: Int) async -> (image: UIImage?, captures: Int) {
        var previous: [UInt8]?
        var image: UIImage?
        // The page's fonts loaded and one more frame drawn before the first capture.
        _ = try? await webView.callAsyncJavaScript("try { await document.fonts.ready; } catch (e) {} await new Promise((r) => requestAnimationFrame(r)); return 1;", arguments: [:], in: nil, contentWorld: .page)
        for index in 0 ..< max(2, maxCount) {
            _ = try? await webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))); return 1;", arguments: [:], in: nil, contentWorld: .page)
            try? await Task.sleep(nanoseconds: UInt64(RelaySnapshotSheet.settleBeforeCapture * 1_000_000_000))
            image = await RelaySnapshotSheet.snapshot(webView)
            let sample = image.flatMap(RelaySnapshotSheet.sample)
            if let sample, let previous, RelaySnapshotSheet.agree(sample, previous) {
                return (image, index + 1)
            }
            previous = sample
        }
        return (nil, max(2, maxCount))
    }

    /// The drawer's capture: the page's fonts and two frames in the window (so its script, timers and layout ran at
    /// full rate), then the web view leaves the window and `takeSnapshot` paints it in the web process.
    ///
    /// Why: in a shown window WKWebView's `takeSnapshot` renders the live layer tree through the render server, with
    /// whatever its tiles hold at that moment. After a cold launch those tiles could still be unpainted or stale
    /// surfaces, so 7 of 118 drawer renders came out with a smeared, opaque plate over the top third, and two captures
    /// in a row agreed on it (2026-12-05). Out of every window WebKit paints the requested rect itself, from the DOM, at
    /// the page's device scale (docs/relay-agent-offscreen.md: the detached placement's snapshot was right, and a view
    /// that `isHidden` in a window came out transparent, the render-server path). The page is thrown away afterwards.
    @MainActor
    public static func captureDetached(_ webView: WKWebView, timeout: TimeInterval = 3.0) async -> UIImage? {
        _ = try? await webView.callAsyncJavaScript("try { await document.fonts.ready; } catch (e) {} await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))); return 1;", arguments: [:], in: nil, contentWorld: .page)
        try? await Task.sleep(nanoseconds: UInt64(RelaySnapshotSheet.settleBeforeCapture * 1_000_000_000))
        webView.removeFromSuperview()
        let configuration = WKSnapshotConfiguration()
        // The page is drawn now, in the web process: no presentation update to wait for (a detached view may never
        // get one).
        configuration.afterScreenUpdates = false
        return await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            var resumed = false
            webView.takeSnapshot(with: configuration) { image, _ in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: image)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: nil)
            }
        }
    }

    /// A 24 × 24 RGBA sample of an image.
    static func sample(_ image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else {
            return nil
        }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    /// Two samples agree: no channel of any sample pixel differs by more than 12.
    static func agree(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else {
            return false
        }
        for index in 0 ..< a.count where abs(Int(a[index]) - Int(b[index])) > 12 {
            return false
        }
        return true
    }

    public static func capture(_ webView: WKWebView, count: Int) async -> UIImage? {
        var image: UIImage?
        for _ in 0 ..< max(1, count) {
            _ = try? await webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))); return 1;", arguments: [:], in: nil, contentWorld: .page)
            try? await Task.sleep(nanoseconds: UInt64(RelaySnapshotSheet.settleBeforeCapture * 1_000_000_000))
            image = await RelaySnapshotSheet.snapshot(webView)
        }
        return image
    }

    /// `takeSnapshot` of a web view as it lays out now (WebKit paints it in its own process, offscreen included:
    /// docs/relay-agent-offscreen.md, the placement table).
    @MainActor
    public static func snapshot(_ webView: WKWebView) async -> UIImage? {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

extension RelayWidgetHost {
    /// Waits until the page has no native helper call running for 400 ms (a call that starts after another one ended,
    /// as a fetch that falls back to a browse, is waited for too), at most `most` seconds; returns how long it waited.
    static func waitForNativeCalls(_ page: RelayAppPage, at most: TimeInterval) async -> Int {
        let started = Date()
        var quietSince: Date?
        while Date().timeIntervalSince(started) < most {
            if page.nativeInFlight == 0 {
                let since = quietSince ?? Date()
                quietSince = since
                if Date().timeIntervalSince(since) >= 0.4 {
                    break
                }
            } else {
                quietSince = nil
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Int(Date().timeIntervalSince(started) * 1000.0)
    }

    /// One of the app's widgets for a bot to look at (`widget_snapshot`): a fresh page of its entry at `frameSize`
    /// in `theme`, in the holder, in snapshot mode; waits for ready (the widget's signal, else auto) and for it to
    /// settle, at most `timeout`, then `takeSnapshot`. The tab's own tile and its page are left alone.
    /// `stable`: capture until two captures in a row agree (the Apps drawer keeps these pictures; a single early
    /// capture could hold a half-composited page).
    public func offscreenSnapshot(app: String, spec: RelayWidgetSpec, size: RelayWidgetSize, frameSize: CGSize, theme: RelayWidgetTheme, timeout: TimeInterval, versionSwitched: Bool = false, stable: Bool = false, browse: TimeInterval? = nil) async -> RelayOffscreenShot {
        let started = Date()
        var report: [String: Any] = ["id": spec.id, "name": spec.name, "size": size.rawValue, "theme": theme.name, "rendered_by": "offscreen", "viewport": [Int(frameSize.width), Int(frameSize.height)]]
        guard let manager = self.snapshotManager, let snapshot = manager.headSnapshot(app) else {
            report["rendered"] = false
            report["reason"] = "the app's version is not on the device"
            return RelayOffscreenShot(image: nil, size: frameSize, report: report)
        }
        report["version"] = snapshot.version
        let page = RelayAppPage(manager: manager, appId: app, purpose: .widget(spec, size), widgetTheme: theme, frame: CGRect(origin: .zero, size: frameSize))
        page.snapshotMode = true
        page.snapshotAllowsBrowse = browse != nil
        let since = Int64(started.timeIntervalSince1970 * 1000.0)
        var ready: RelayAppPage.WidgetReady?
        page.onWidgetReady = { value in
            if ready == nil || value.how == "signal" {
                ready = value
            }
        }
        let holder = self.offscreenHolder()
        holder.addSubview(page.webView)
        defer {
            page.webView.stopLoading()
            page.webView.removeFromSuperview()
        }
        page.load()
        let load = await page.waitForLoad(version: nil, timeout: timeout)
        let deadline = started.addingTimeInterval(timeout)
        while (ready == nil || ready?.how != "signal") && Date() < deadline {
            // An auto ready is enough once 1.5 s have passed without the widget's own signal.
            if let ready, ready.how != "signal", Date().timeIntervalSince(started) > 1.5 {
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if let browse {
            report["native_wait_ms"] = await RelayWidgetHost.waitForNativeCalls(page, at: browse)
        }
        let settled = ready != nil ? await page.widgetSettled(timeout: 1.0) : false
        if browse != nil {
            report["native"] = manager.native.activity.entries(app: app, since: since).filter { $0.origin == "snapshot" }.map { $0.json }
        }
        let shotStarted = Date()
        let captures: Int
        let image: UIImage?
        if stable {
            // Painted by the web process out of the window (`captureDetached`), not read from the live tiles.
            image = await RelaySnapshotSheet.captureDetached(page.webView)
            captures = 1
            report["stable"] = image != nil
            report["capture"] = "detached"
            if let image {
                report["pixels"] = [Int(image.size.width * image.scale), Int(image.size.height * image.scale)]
            }
        } else {
            captures = RelaySnapshotSheet.captures(versionSwitched: versionSwitched)
            image = await RelaySnapshotSheet.capture(page.webView, count: captures)
        }
        report["captures"] = captures
        report["snapshot_ms"] = Int(Date().timeIntervalSince(shotStarted) * 1000.0)
        if let load {
            report["load_ms"] = load.durationMs
        }
        report["settled"] = settled
        let lines = page.console
        report["errors"] = Array(lines.filter { RelayAppPage.isErrorLine($0) }.suffix(10))
        report["console"] = Array(lines.suffix(12))
        if let ready {
            report["rendered"] = true
            report["ready"] = ready.how
            report["ready_ms"] = ready.ms
            report["overflow"] = ["x": ready.overflowX, "y": ready.overflowY, "viewport": [Int(ready.viewport.width), Int(ready.viewport.height)], "content": [Int(ready.content.width), Int(ready.content.height)]]
            report["background"] = RelayWidgetHost.describeBackground(ready.background, html: ready.htmlBackground)
        } else {
            report["rendered"] = image != nil
            report["ready"] = "timeout"
            report["reason"] = load == nil ? "the page did not load within \(Int(timeout * 1000)) ms" : "never ready within \(Int(timeout * 1000)) ms"
        }
        if image != nil, RelaySnapshotSheet.looksBlank(image) {
            report["blank"] = true
        }
        report["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        self.note("snapshot \(app)/\(spec.id)@\(size.rawValue) \(theme.name): \(report["ready"] ?? "") \(report["total_ms"] ?? 0) ms")
        return RelayOffscreenShot(image: image, size: frameSize, report: report)
    }

    /// The app's page for a bot to look at (`app_snapshot`): a fresh page (never the person's open app screen) at
    /// `frameSize`, `path`, in the theme, in snapshot mode; waits for the load and a short settle, then
    /// `takeSnapshot` of the first screen, or with `full` of the page up to `maxFullHeight` points.
    public func offscreenPageSnapshot(app: String, path: String, frameSize: CGSize, dark: Bool, full: Bool, timeout: TimeInterval, maxFullHeight: CGFloat = 2400.0, versionSwitched: Bool = false, browse: TimeInterval? = nil) async -> RelayOffscreenShot {
        let started = Date()
        var report: [String: Any] = ["theme": dark ? "dark" : "light", "path": path, "viewport": [Int(frameSize.width), Int(frameSize.height)], "rendered_by": "offscreen"]
        guard let manager = self.snapshotManager, let snapshot = manager.headSnapshot(app) else {
            report["rendered"] = false
            report["reason"] = "the app's version is not on the device"
            return RelayOffscreenShot(image: nil, size: frameSize, report: report)
        }
        report["version"] = snapshot.version
        let page = RelayAppPage(manager: manager, appId: app, purpose: .show, frame: CGRect(origin: .zero, size: frameSize))
        page.snapshotMode = true
        page.snapshotAllowsBrowse = browse != nil
        let since = Int64(started.timeIntervalSince1970 * 1000.0)
        page.startPath = path
        page.webView.overrideUserInterfaceStyle = dark ? .dark : .light
        page.openExternal = { _ in }
        let holder = self.offscreenHolder()
        holder.addSubview(page.webView)
        defer {
            page.webView.stopLoading()
            page.webView.removeFromSuperview()
        }
        page.load()
        let load = await page.waitForLoad(version: nil, timeout: timeout)
        // The page's first fetches and frames (a dashboard drawing its data).
        try? await Task.sleep(nanoseconds: 600_000_000)
        if let browse {
            // `browse: true`: its relay.fetch / relay.browse calls run to their end (or `browse` seconds), and the
            // report says what each did.
            report["native_wait_ms"] = await RelayWidgetHost.waitForNativeCalls(page, at: browse)
            try? await Task.sleep(nanoseconds: 300_000_000)
            report["native"] = manager.native.activity.entries(app: app, since: since).filter { $0.origin == "snapshot" }.map { $0.json }
        }
        let info = (try? await page.webView.callAsyncJavaScript("await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))); const b = document.body; return {title: document.title || '', text: (b ? b.innerText : '').slice(0, 4000), height: Math.max(document.documentElement.scrollHeight, b ? b.scrollHeight : 0)};", arguments: [:], in: nil, contentWorld: .page)) as? [String: Any] ?? [:]
        let contentHeight = (info["height"] as? NSNumber)?.doubleValue ?? Double(frameSize.height)
        var shotSize = frameSize
        if full, contentHeight > Double(frameSize.height) + 1.0 {
            shotSize.height = min(CGFloat(contentHeight), maxFullHeight)
            page.webView.frame.size = shotSize
            try? await Task.sleep(nanoseconds: 250_000_000)
            report["truncated"] = CGFloat(contentHeight) > maxFullHeight
        }
        let shotStarted = Date()
        let captures = RelaySnapshotSheet.captures(versionSwitched: versionSwitched)
        let image = await RelaySnapshotSheet.capture(page.webView, count: captures)
        report["captures"] = captures
        report["snapshot_ms"] = Int(Date().timeIntervalSince(shotStarted) * 1000.0)
        report["rendered"] = image != nil
        if let load {
            report["load_ms"] = load.durationMs
        }
        if load == nil {
            report["reason"] = "the page did not finish loading within \(Int(timeout * 1000)) ms"
        }
        report["title"] = info["title"] as? String ?? ""
        report["text"] = info["text"] as? String ?? ""
        report["content_height"] = Int(contentHeight)
        report["full_page"] = full
        let lines = page.console
        report["errors"] = Array(lines.filter { RelayAppPage.isErrorLine($0) }.suffix(10))
        report["console"] = Array(lines.suffix(12))
        if image != nil, RelaySnapshotSheet.looksBlank(image) {
            report["blank"] = true
        }
        report["total_ms"] = Int(Date().timeIntervalSince(started) * 1000.0)
        self.note("page snapshot \(app)\(path) \(dark ? "dark" : "light"): \(report["total_ms"] ?? 0) ms")
        return RelayOffscreenShot(image: image, size: shotSize, report: report)
    }
}
