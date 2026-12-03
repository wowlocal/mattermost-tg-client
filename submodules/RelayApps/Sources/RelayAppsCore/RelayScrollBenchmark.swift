#if DEBUG
import Foundation
import UIKit
import QuartzCore

/// Frame pacing from an in-app `CADisplayLink` (design §3.4): per tick `dt = timestamp − last` and the frame's
/// budget `expected = targetTimestamp − timestamp`; a frame counts as dropped when `dt > 1.5·expected` (`round(dt /
/// expected) − 1` of them), and hitch time is `Σ max(0, dt − expected)`, reported per second of the run (Apple's
/// "hitch ratio": under 5 ms/s is good). It sees what the main thread and its commits cost; the render server's own
/// hitches need Instruments.
final class RelayFramePacer {
    private var last: CFTimeInterval?
    private(set) var intervals: [Double] = []
    private(set) var budgets: [Double] = []
    private(set) var dropped = 0
    private(set) var hitch: Double = 0.0
    private var started: CFTimeInterval?
    private var ended: CFTimeInterval?

    func tick(timestamp: CFTimeInterval, target: CFTimeInterval) {
        let expected = max(1.0 / 240.0, target - timestamp)
        if let last = self.last {
            let dt = timestamp - last
            self.intervals.append(dt)
            self.budgets.append(expected)
            if dt > 1.5 * expected {
                self.dropped += max(0, Int((dt / expected).rounded()) - 1)
            }
            self.hitch += max(0.0, dt - expected)
        } else {
            self.started = timestamp
        }
        self.last = timestamp
        self.ended = timestamp
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[index]
    }

    func summary() -> [String: Any] {
        let duration = max(0.001, (self.ended ?? 0.0) - (self.started ?? 0.0))
        let sorted = self.intervals.sorted()
        let ms = { (v: Double) -> Double in (v * 10000.0).rounded() / 10.0 }
        let budget = RelayFramePacer.percentile(self.budgets.sorted(), 0.5)
        let p99 = RelayFramePacer.percentile(sorted, 0.99)
        let maxDt = sorted.last ?? 0.0
        let hitchRatio = self.hitch * 1000.0 / duration
        return [
            "frames": self.intervals.count,
            "duration_s": (duration * 100.0).rounded() / 100.0,
            "fps": (Double(self.intervals.count) / duration * 10.0).rounded() / 10.0,
            "budget_ms": ms(budget),
            "dt_ms": ["median": ms(RelayFramePacer.percentile(sorted, 0.5)), "p95": ms(RelayFramePacer.percentile(sorted, 0.95)), "p99": ms(p99), "max": ms(maxDt)],
            "dropped": self.dropped,
            "hitch_ms_per_s": (hitchRatio * 10.0).rounded() / 10.0,
            // The design's bar: hitch ratio under 5 ms/s, p99 within 16.7 ms, no frame over 33 ms.
            "pass": hitchRatio < 5.0 && p99 <= 0.0167 && maxDt <= 0.0334
        ]
    }
}

/// A `CADisplayLink` target that does not retain its owner.
private final class RelayDisplayLinkProxy: NSObject {
    var onTick: ((CADisplayLink) -> Void)?

    @objc func tick(_ link: CADisplayLink) {
        self.onTick?(link)
    }
}

/// The DEBUG scroll benchmark (docs/relay-agent-browser.md, "Widgets"; the lead's review of the design): runs on the
/// person's phone without Xcode. Touch and hold the Apps tab's title (or the debug remote's `apps do=scrollbench`):
/// it swaps the tab's grid for a test grid (a local app with up to 12 widgets, S/M/L, and 64 icons; nothing is
/// synced), and for each configuration of the matrix (widgets 0/4/8/12 × glass liquid/blur/none × policy live /
/// snapshotWhileScrolling / snapshotOnly, one CSS-animated widget) waits for the tiles to settle, then flings the
/// grid by itself, 5 × down and up at 4000 pt/s with UIScrollView's normal deceleration (0.998 per ms), driven by the
/// same display link that measures it (`RelayFramePacer`). Then it puts the real grid back, shows the numbers and
/// POSTs them to the plugin (`/v2/debug/bench`, kept per person), where the agent reads them.
@MainActor
public final class RelayScrollBenchmark {
    struct Config {
        var widgets: Int
        var glass: RelayTileGlass
        var policy: RelayWidgetHost.Policy
        var animated: Bool
        /// `web` (a `WKWebView` per widget) or `telegram` (Telegram's native widget runtime, from the test widget's
        /// `tg_entry`; docs/relay-telegram-widgets.md §4.3). Telegram runs need a native renderer (`RelayNativeWidgets.make`).
        var renderer: String = "web"

        var name: String {
            return "\(self.widgets)w \(self.glass.rawValue) \(self.policy.rawValue)\(self.animated ? " +anim" : "")\(self.renderer == "telegram" ? " tg" : "")"
        }

        var json: [String: Any] {
            return ["widgets": self.widgets, "glass": self.glass.rawValue, "policy": self.policy.rawValue, "animated": self.animated, "renderer": self.renderer]
        }
    }

    static let appId = "relay-bench-local"
    static let iconCount = 64
    static let sizes: [RelayWidgetSize] = [.s, .s, .m, .s, .s, .l, .s, .s, .m, .s, .s, .m]
    /// The last run (the debug remote's `apps do=bench-state`).
    public static var status: [String: Any] = ["state": "idle"]

    private weak var tab: RelayAppsGridView?
    private let manager: RelayAppsManager
    let matrix: String
    private var configs: [Config] = []
    private var current: Config?
    private var results: [[String: Any]] = []
    private var cancelled = false
    private let hud = UIView()
    private let hudLabel = UILabel()
    private var resultsView: UIView?
    var onFinish: (() -> Void)?

    init(grid: RelayAppsGridView, manager: RelayAppsManager, matrix: String) {
        self.tab = grid
        self.manager = manager
        self.matrix = matrix
        self.configs = RelayScrollBenchmark.configs(matrix)
    }

    static func configs(_ matrix: String) -> [Config] {
        switch matrix {
        case "full":
            var out: [Config] = []
            for widgets in [0, 4, 8, 12] {
                for glass in RelayTileGlass.allCases {
                    for policy in RelayWidgetHost.Policy.allCases {
                        if widgets == 0 && policy != .live {
                            continue
                        }
                        out.append(Config(widgets: widgets, glass: glass, policy: policy, animated: false))
                    }
                }
            }
            out.append(Config(widgets: 8, glass: .liquid, policy: .live, animated: true))
            for widgets in [4, 8, 12] {
                out.append(Config(widgets: widgets, glass: .liquid, policy: .live, animated: false, renderer: "telegram"))
            }
            return out.filter { $0.renderer == "web" || RelayNativeWidgets.make != nil }
        case "smoke":
            // The simulator check: one run each of the main kinds, short.
            return [Config(widgets: 0, glass: .liquid, policy: .live, animated: false), Config(widgets: 8, glass: .liquid, policy: .live, animated: false), Config(widgets: 8, glass: .blur, policy: .snapshotWhileScrolling, animated: true), Config(widgets: 8, glass: .liquid, policy: .live, animated: false, renderer: "telegram")].filter { $0.renderer == "web" || RelayNativeWidgets.make != nil }
        default:
            return [
                Config(widgets: 0, glass: .liquid, policy: .live, animated: false),
                Config(widgets: 4, glass: .liquid, policy: .live, animated: false),
                Config(widgets: 8, glass: .liquid, policy: .live, animated: false),
                Config(widgets: 12, glass: .liquid, policy: .live, animated: false),
                Config(widgets: 8, glass: .blur, policy: .live, animated: false),
                Config(widgets: 8, glass: .none, policy: .live, animated: false),
                Config(widgets: 8, glass: .liquid, policy: .snapshotWhileScrolling, animated: false),
                Config(widgets: 8, glass: .liquid, policy: .snapshotOnly, animated: false),
                Config(widgets: 8, glass: .liquid, policy: .live, animated: true),
                // The same test widget drawn by Telegram's runtime from its `tg_entry` (no web views).
                Config(widgets: 4, glass: .liquid, policy: .live, animated: false, renderer: "telegram"),
                Config(widgets: 8, glass: .liquid, policy: .live, animated: false, renderer: "telegram"),
                Config(widgets: 12, glass: .liquid, policy: .live, animated: false, renderer: "telegram")
            ].filter { $0.renderer == "web" || RelayNativeWidgets.make != nil }
        }
    }

    /// The test widgets' specs (the tab asks while the test grid shows).
    func spec(app: String, widget: String) -> RelayWidgetSpec? {
        guard app == RelayScrollBenchmark.appId, widget.hasPrefix("b"), let index = Int(widget.dropFirst()), index < RelayScrollBenchmark.sizes.count else {
            return nil
        }
        let animated = index == 0 && (self.current?.animated ?? false)
        let size = RelayScrollBenchmark.sizes[index]
        return RelayWidgetSpec(id: widget, name: "Metric \(index + 1)", entry: animated ? "anim.html" : "w.html", sizes: [size], defaultSize: size, open: "/", interactive: false, tgEntry: "\(widget).tg.html", renderer: self.current?.renderer ?? "web")
    }

    private func items(for config: Config) -> [RelayAppsGridItem] {
        var items: [RelayAppsGridItem] = [.browser]
        var icon = 0
        for index in 0 ..< config.widgets {
            items.append(.widget(app: RelayScrollBenchmark.appId, widget: "b\(index)", size: RelayScrollBenchmark.sizes[index]))
            for _ in 0 ..< 3 where icon < RelayScrollBenchmark.iconCount {
                items.append(.app("relay-bench-icon-\(icon)"))
                icon += 1
            }
        }
        while icon < RelayScrollBenchmark.iconCount {
            items.append(.app("relay-bench-icon-\(icon)"))
            icon += 1
        }
        return items
    }

    private func installApps() {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        func summary(_ id: String, _ name: String, _ icon: String, _ color: String) -> RelayAppSummary {
            return RelayAppSummary(id: id, name: name, icon: icon, color: color, botUserId: "", botUsername: "bench", botDisplayName: "Benchmark", channelId: "", head: "v1", versions: nil, createdAt: now, updatedAt: now, dataEtag: nil, dataUpdatedAt: now)
        }
        var files: [String: Data] = ["index.html": Data(RelayScrollBenchmark.appPage.utf8), "w.html": Data(RelayScrollBenchmark.widgetPage(animated: false).utf8), "anim.html": Data(RelayScrollBenchmark.widgetPage(animated: true).utf8)]
        for (index, size) in RelayScrollBenchmark.sizes.enumerated() {
            files["b\(index).tg.html"] = Data(RelayScrollBenchmark.telegramWidgetPage(index: index, size: size).utf8)
        }
        self.manager.setLocalApp(summary(RelayScrollBenchmark.appId, "Bench", "⏱", "#5856d6"), files: files)
        let emoji = ["💧", "📈", "🗓", "🧾", "🎧", "🏃", "🍎", "📚"]
        let colors = ["#2a9df4", "#34c759", "#ff9500", "#af52de", "#ff2d55", "#5ac8fa", "#5856d6", "#ffcc00"]
        for index in 0 ..< RelayScrollBenchmark.iconCount {
            self.manager.setLocalApp(summary("relay-bench-icon-\(index)", "App \(index + 1)", emoji[index % emoji.count], colors[index % colors.count]), files: ["index.html": Data(RelayScrollBenchmark.appPage.utf8)])
        }
    }

    func start() {
        RelayScrollBenchmark.status = ["state": "running", "matrix": self.matrix, "runs": self.configs.count, "done": 0]
        Task { @MainActor in
            await self.run()
        }
    }

    private func run() async {
        guard let tab = self.tab, let collectionView = tab.debugCollectionView else {
            self.onFinish?()
            return
        }
        let host = self.manager.widgets
        let native = self.manager.nativeWidgets
        let savedPolicy = host.policy
        let savedGlass = tab.glass
        let started = Date()
        self.showHUD(in: tab.superview ?? tab)
        self.installApps()
        for (index, config) in self.configs.enumerated() {
            if self.cancelled {
                break
            }
            self.current = config
            self.hudLabel.text = "Scroll benchmark \(index + 1)/\(self.configs.count) · \(config.name)\nKeep still · tap to cancel"
            host.tearDownAll()
            native.tearDownAll()
            host.policy = config.policy
            tab.benchApply(items: self.items(for: config), glass: config.glass)
            // Settle: the tiles on screen show their widget (at most 6 s), then a second of quiet.
            let settleStart = Date()
            while Date().timeIntervalSince(settleStart) < 6.0 && !self.cancelled {
                let state = host.displayedSettled()
                let drawn = native.displayedCounts()
                if state.displayed == state.settled && drawn.displayed == drawn.drawn && Date().timeIntervalSince(settleStart) > 1.0 {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            // A warm pass: down the grid half a screen at a time, letting each stop make its pages and snapshots,
            // so every configuration is measured in its steady state (no page is made during a fling).
            await self.warmPass(collectionView)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let settled = host.displayedSettled()
            var result = await self.fling(collectionView, cycles: self.matrix == "smoke" ? 2 : 5)
            result["config"] = config.json
            result["name"] = config.name
            result["settle_ms"] = Int(Date().timeIntervalSince(settleStart) * 1000.0)
            result["tiles_settled"] = "\(settled.settled)/\(settled.displayed)"
            let nativeCounts = native.displayedCounts()
            if config.renderer == "telegram" {
                result["native_tiles_drawn"] = "\(nativeCounts.drawn)/\(nativeCounts.displayed)"
                result["native_slowest_first_frame_ms"] = (nativeCounts.slowestFirstFrameMs * 10.0).rounded() / 10.0
                result["native_made"] = native.made
            }
            // Relay's own memory after the run (phys_footprint): web widgets' pages live in WebContent processes,
            // which this does not count; native widgets live here.
            result["app_footprint_mb"] = RelayScrollBenchmark.footprintMB()
            self.results.append(result)
            RelayScrollBenchmark.status["done"] = index + 1
        }
        // The real grid back.
        host.tearDownAll()
        native.tearDownAll()
        host.policy = savedPolicy
        self.current = nil
        tab.benchApply(items: nil, glass: savedGlass)
        self.manager.removeLocalApps()
        tab.reload()
        self.hud.removeFromSuperview()
        let report = self.report(started: started)
        RelayScrollBenchmark.status = ["state": self.cancelled ? "cancelled" : "posting", "report": report]
        let posted = await self.post(report)
        RelayScrollBenchmark.status = ["state": self.cancelled ? "cancelled" : "done", "report": report, "posted": posted]
        self.showResults(in: tab.superview ?? tab, report: report, posted: posted)
        self.onFinish?()
    }

    private func warmPass(_ collectionView: UICollectionView) async {
        let minY = -collectionView.adjustedContentInset.top
        let maxY = max(minY, collectionView.contentSize.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
        var y = minY
        while y < maxY && !self.cancelled {
            y = min(maxY, y + collectionView.bounds.height * 0.5)
            collectionView.setContentOffset(CGPoint(x: 0.0, y: y), animated: false)
            self.tab?.benchWindowUpdate()
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        collectionView.setContentOffset(CGPoint(x: 0.0, y: minY), animated: false)
        self.tab?.benchWindowUpdate()
    }

    /// 2 × `cycles` flings from the top: 4000 pt/s, decelerating as UIScrollView's normal rate, the next one the
    /// other way when it slows under 120 pt/s or reaches an end. The display link that drives it measures it.
    private func fling(_ collectionView: UICollectionView, cycles: Int) async -> [String: Any] {
        let pacer = RelayFramePacer()
        let proxy = RelayDisplayLinkProxy()
        let link = CADisplayLink(target: proxy, selector: #selector(RelayDisplayLinkProxy.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80.0, maximum: 120.0, preferred: 120.0)
        }
        let minY = -collectionView.adjustedContentInset.top
        let maxY = max(minY, collectionView.contentSize.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: 0.0, y: minY), animated: false)
        var velocity: CGFloat = 4000.0
        var flings = 0
        var last: CFTimeInterval?
        var maxLive = 0
        var maxPages = 0
        let host = self.manager.widgets
        host.scrollingChanged(true)
        self.manager.nativeWidgets.scrollingChanged(true)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            proxy.onTick = { [weak self] link in
                pacer.tick(timestamp: link.timestamp, target: link.targetTimestamp)
                let dt = last.map { link.timestamp - $0 } ?? 0.0
                last = link.timestamp
                var y = collectionView.contentOffset.y + velocity * CGFloat(dt)
                velocity *= CGFloat(pow(0.998, dt * 1000.0))
                var turn = abs(velocity) < 120.0
                if y >= maxY {
                    y = maxY
                    turn = turn || velocity > 0.0
                } else if y <= minY {
                    y = minY
                    turn = turn || velocity < 0.0
                }
                collectionView.contentOffset = CGPoint(x: 0.0, y: y)
                let counts = host.displayedSettled()
                maxLive = max(maxLive, counts.live)
                maxPages = max(maxPages, counts.pages)
                if turn {
                    flings += 1
                    velocity = (y >= (minY + maxY) / 2.0 ? -4000.0 : 4000.0)
                }
                if flings >= cycles * 2 || (self?.cancelled ?? true) {
                    proxy.onTick = nil
                    link.invalidate()
                    continuation.resume()
                }
            }
            link.add(to: .main, forMode: .common)
        }
        host.scrollingChanged(false)
        self.manager.nativeWidgets.scrollingChanged(false)
        var out = pacer.summary()
        // Live: web views of tiles in the window (at most 8); pages: all of them, the detached LRU (4) included.
        out["max_live_widgets"] = maxLive
        out["max_widget_pages"] = maxPages
        out["scroll_range_pt"] = Int(maxY - minY)
        return out
    }

    private func report(started: Date) -> [String: Any] {
        var system = utsname()
        uname(&system)
        let model = withUnsafePointer(to: &system.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        let screen = UIScreen.main
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let footprint = RelayScrollBenchmark.footprintMB()
        let passes = self.results.filter { ($0["pass"] as? Bool) == true }.count
        return [
            "v": 1,
            "kind": "apps_scroll",
            "run_id": UUID().uuidString.lowercased(),
            "matrix": self.matrix,
            "started_at": Int64(started.timeIntervalSince1970 * 1000.0),
            "duration_s": Int(Date().timeIntervalSince(started)),
            "cancelled": self.cancelled,
            "device": [
                "model": model,
                "system": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                "simulator": model == "arm64" || model == "x86_64",
                "max_fps": screen.maximumFramesPerSecond,
                "screen": [Int(screen.bounds.width), Int(screen.bounds.height)],
                "scale": screen.scale,
                "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled,
                "thermal": thermal,
                "app_footprint_mb": footprint
            ],
            "theme": self.manager.widgets.theme.name,
            "method": "in-app CADisplayLink (80-120 Hz); 5 × down and up flings at 4000 pt/s, decelerating 0.998/ms, set by the same display link; widgets: a local test app (static number, label, SVG sparkline; +anim: one CSS-animated); render-server hitches are not visible here (Instruments)",
            "passed": "\(passes)/\(self.results.count)",
            "runs": self.results
        ]
    }

    /// Relay's `phys_footprint` in MB (what jetsam counts), 0 when it cannot be read.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / (1024 * 1024)) : 0
    }

    private func post(_ report: [String: Any]) async -> String {
        guard let body = try? JSONSerialization.data(withJSONObject: report) else {
            return "not posted: the report is not JSON"
        }
        guard let response = await self.manager.request("POST", "v2/debug/bench", body: body) else {
            return "not posted: the server could not be reached"
        }
        if response.status == 200 || response.status == 201 {
            let id = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any])?["id"] as? String ?? ""
            return "posted to the server (\(id))"
        }
        return "not posted: HTTP \(response.status) \(String(data: response.body.prefix(200), encoding: .utf8) ?? "")"
    }

    // MARK: On screen

    private func showHUD(in view: UIView) {
        self.hud.backgroundColor = UIColor(white: 0.0, alpha: 0.72)
        self.hud.layer.cornerRadius = 14.0
        self.hud.layer.cornerCurve = .continuous
        self.hudLabel.numberOfLines = 2
        self.hudLabel.textColor = .white
        self.hudLabel.font = .monospacedSystemFont(ofSize: 12.0, weight: .medium)
        self.hudLabel.textAlignment = .center
        self.hud.addSubview(self.hudLabel)
        self.hud.accessibilityIdentifier = "relay-bench-hud"
        let width = min(view.bounds.width - 32.0, 360.0)
        self.hud.frame = CGRect(x: floor((view.bounds.width - width) / 2.0), y: view.safeAreaInsets.top + 52.0, width: width, height: 48.0)
        self.hudLabel.frame = self.hud.bounds.insetBy(dx: 10.0, dy: 4.0)
        self.hud.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.cancelTap)))
        view.addSubview(self.hud)
    }

    @objc private func cancelTap() {
        self.cancelled = true
        self.hudLabel.text = "Cancelling…"
    }

    private func showResults(in view: UIView, report: [String: Any], posted: String) {
        let card = UIView(frame: view.bounds.insetBy(dx: 12.0, dy: 0.0))
        card.frame.origin.y = view.safeAreaInsets.top + 40.0
        card.frame.size.height = view.bounds.height - card.frame.minY - view.safeAreaInsets.bottom - 70.0
        card.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.97)
        card.layer.cornerRadius = 20.0
        card.layer.cornerCurve = .continuous
        card.layer.shadowOpacity = 0.25
        card.layer.shadowRadius = 20.0
        card.accessibilityIdentifier = "relay-bench-results"
        let text = UITextView(frame: card.bounds.insetBy(dx: 10.0, dy: 10.0).offsetBy(dx: 0.0, dy: 0.0))
        text.frame.size.height -= 50.0
        text.isEditable = false
        text.backgroundColor = .clear
        text.font = .monospacedSystemFont(ofSize: 10.0, weight: .regular)
        text.text = RelayScrollBenchmark.summaryText(report, posted: posted)
        text.accessibilityIdentifier = "relay-bench-results-text"
        card.addSubview(text)
        let copy = UIButton(type: .system)
        copy.setTitle("Copy JSON", for: .normal)
        copy.frame = CGRect(x: 10.0, y: card.bounds.height - 48.0, width: card.bounds.width / 2.0 - 15.0, height: 40.0)
        copy.addAction(UIAction { _ in
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                UIPasteboard.general.string = String(data: data, encoding: .utf8)
            }
        }, for: .touchUpInside)
        let close = UIButton(type: .system)
        close.setTitle("Close", for: .normal)
        close.titleLabel?.font = .boldSystemFont(ofSize: 17.0)
        close.accessibilityIdentifier = "relay-bench-close"
        close.frame = CGRect(x: card.bounds.width / 2.0 + 5.0, y: card.bounds.height - 48.0, width: card.bounds.width / 2.0 - 15.0, height: 40.0)
        close.addAction(UIAction { [weak card] _ in
            card?.removeFromSuperview()
        }, for: .touchUpInside)
        card.addSubview(copy)
        card.addSubview(close)
        view.addSubview(card)
        self.resultsView = card
    }

    static func summaryText(_ report: [String: Any], posted: String) -> String {
        var lines: [String] = []
        let device = report["device"] as? [String: Any] ?? [:]
        lines.append("Scroll benchmark (\(report["matrix"] ?? ""))  \(report["passed"] ?? "") pass")
        lines.append("\(device["model"] ?? "") · \(device["system"] ?? "") · \(device["max_fps"] ?? "") Hz · \(report["theme"] ?? "")")
        lines.append("low power \(device["low_power"] ?? "") · thermal \(device["thermal"] ?? "") · app \(device["app_footprint_mb"] ?? "") MB")
        lines.append("")
        lines.append("run              fps  p99  max hitch drp  MB")
        for run in report["runs"] as? [[String: Any]] ?? [] {
            let dt = run["dt_ms"] as? [String: Any] ?? [:]
            // Short names: the table fits a phone's width at 10 pt.
            let short = (run["name"] as? String ?? "").replacingOccurrences(of: "snapshotWhileScrolling", with: "snapScroll").replacingOccurrences(of: "snapshotOnly", with: "snapOnly").replacingOccurrences(of: " live", with: "")
            let name = short.padding(toLength: 16, withPad: " ", startingAt: 0)
            let fps = String(format: "%4.0f", (run["fps"] as? Double) ?? 0.0)
            let p99 = String(format: "%5.1f", (dt["p99"] as? Double) ?? 0.0)
            let max = String(format: "%5.1f", (dt["max"] as? Double) ?? 0.0)
            let hitch = String(format: "%5.1f", (run["hitch_ms_per_s"] as? Double) ?? 0.0)
            let drop = String(format: "%3d", (run["dropped"] as? Int) ?? 0)
            let memory = String(format: "%4d", (run["app_footprint_mb"] as? Int) ?? 0)
            lines.append("\(name)\(fps)\(p99)\(max)\(hitch)\(drop)\(memory) \((run["pass"] as? Bool) == true ? "✓" : "✗")")
        }
        lines.append("")
        lines.append("Pass: hitch < 5 ms/s, p99 ≤ 16.7 ms, max ≤ 33 ms.")
        lines.append(posted)
        return lines.joined(separator: "\n")
    }

    // MARK: Pages

    /// The test widget in Telegram's format (profile 1, SDK v1): the same number, label and sparkline as
    /// `widgetPage`, drawn by Telegram's runtime (inline SVG; no `vh`, which profile 1 leaves out).
    static func telegramWidgetPage(index: Int, size: RelayWidgetSize) -> String {
        let chart = size == .l ? 150 : 56
        return """
        <!doctype html><meta charset="utf-8">
        <style>
        body{margin:0;padding:14px;font:600 13px system-ui,sans-serif;color:var(--tg-theme-text-color)}
        .l{color:var(--tg-theme-hint-color)} .n{font-size:34px;font-weight:700;letter-spacing:-0.5px;margin-top:6px}
        svg{display:block;width:100%;height:\(chart)px;margin-top:10px;overflow:visible}
        </style>
        <div class=l id=t></div><div class=n id=n></div>
        <svg viewBox="0 0 100 30" preserveAspectRatio="none"><polyline id=p fill="none" style="stroke:var(--tg-theme-accent-text-color);stroke-width:1"/></svg>
        <script>
        const k = \(index);
        document.getElementById('t').textContent = 'Metric ' + (k + 1) + ' · \(size.rawValue.uppercased())';
        document.getElementById('n').textContent = (1234 + k * 97).toLocaleString('en-US');
        const pts = []; for (let i = 0; i <= 24; i++) pts.push((i * 100 / 24).toFixed(1) + ',' + (15 + 11 * Math.sin(i * 0.6 + k)).toFixed(1));
        document.getElementById('p').setAttribute('points', pts.join(' '));
        if (window.TelegramWidget) TelegramWidget.ready();
        </script>
        """
    }

    static let appPage = """
    <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <style>body{font:17px -apple-system,system-ui;margin:0;padding:80px 24px;color:#888}</style><p>A test app of the scroll benchmark.</p>
    """

    static func widgetPage(animated: Bool) -> String {
        let ring = animated ? "<div class=ring></div>" : ""
        return """
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        body{font:600 13px -apple-system,system-ui;padding:14px;box-sizing:border-box;height:100vh;display:flex;flex-direction:column;justify-content:space-between}
        .l{color:var(--relay-secondary)} .n{font-size:34px;font-weight:700;letter-spacing:-0.5px} svg{width:100%;height:36%;overflow:visible}
        .ring{position:absolute;right:14px;top:14px;width:22px;height:22px;border-radius:50%;border:3px solid var(--relay-accent);border-right-color:transparent;animation:spin 1.1s linear infinite}
        @keyframes spin{to{transform:rotate(360deg)}}
        </style>
        <div class=l id=t></div><div class=n id=n></div>\(ring)
        <svg viewBox="0 0 100 30" preserveAspectRatio="none"><polyline id=p fill=none style="stroke:var(--relay-accent);stroke-width:2;vector-effect:non-scaling-stroke"/></svg>
        <script>
        const w = relay.widget, k = parseInt(w.id.slice(1)) || 0;
        document.getElementById('t').textContent = 'Metric ' + (k + 1) + ' · ' + w.size.toUpperCase();
        document.getElementById('n').textContent = (1234 + k * 97).toLocaleString();
        const pts = []; for (let i = 0; i <= 24; i++) pts.push((i * 100 / 24).toFixed(1) + ',' + (15 + 11 * Math.sin(i * 0.6 + k)).toFixed(1));
        document.getElementById('p').setAttribute('points', pts.join(' '));
        </script>
        """
    }
}
#endif
