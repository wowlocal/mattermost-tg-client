import UIKit
import WebKit
import RelayAgentSession

/// The parallel-tasks cost probe (docs/relay-agent-tasks.md, "Measurements"): what do N agent pages on the stage cost?
/// Launch with `RELAYLAB_PROBE=tasks` and:
/// - `RELAYLAB_PROBE_N`: the number of pages (default 1; 0 measures the app with an empty stage);
/// - `RELAYLAB_PROBE_URLS`: a comma list of pages, used in rotation (default: a Wikipedia article, a GitHub repository,
///   a news front page);
/// - `RELAYLAB_PROBE_POPUP=1`: the first page also opens one popup (`window.open`), which goes on the stage over it,
///   as an agent's popup does;
/// - `RELAYLAB_PROBE_IDLE` / `RELAYLAB_PROBE_ACTIVE`: the idle and active phases in seconds (default 30 each);
/// - `RELAYLAB_PROBE_LOAD_MAX`: the longest wait for the pages to load (default 60 s), then 5 s to settle.
/// The pages are full-size `WKWebView`s on the browser's default website data store, on an `AgentOffscreenStage` (a
/// full-size view at index 0 of the window, alpha 0.01, behind the root view), as the agent's stage holds them. After
/// loading they idle, then every page scrolls by most of a screen every 2 s (back to the top at the end).
/// The probe writes its phase to `Documents/tasks-probe.json` in the Lab's data container; the Mac samples the
/// processes (tools outside the repo) and reads the phases from there.
@MainActor
final class LabTasksProbe: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = LabTasksProbe()

    static let defaultURLs = [
        "https://en.wikipedia.org/wiki/Eiffel_Tower",
        "https://github.com/torvalds/linux",
        "https://www.bbc.com/news"
    ]

    private let stage = AgentOffscreenStage()
    private var pages: [WKWebView] = []
    private var popup: WKWebView?
    private var finished: [ObjectIdentifier: Date] = [:]
    private var failures: [ObjectIdentifier: String] = [:]
    private var started = Date()
    private var phase = "starting"
    private var phases: [[String: Any]] = []
    private var scrolls = 0

    func start(in window: UIWindow) {
        let env = ProcessInfo.processInfo.environment
        let count = max(0, Int(env["RELAYLAB_PROBE_N"] ?? "") ?? 1)
        let urls = env["RELAYLAB_PROBE_URLS"].map { $0.split(separator: ",").map(String.init) } ?? LabTasksProbe.defaultURLs
        let wantsPopup = env["RELAYLAB_PROBE_POPUP"] == "1"
        let idle = Double(env["RELAYLAB_PROBE_IDLE"] ?? "") ?? 30.0
        let active = Double(env["RELAYLAB_PROBE_ACTIVE"] ?? "") ?? 30.0
        let loadMax = Double(env["RELAYLAB_PROBE_LOAD_MAX"] ?? "") ?? 60.0
        self.started = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.stage.install(in: window)
            self.enter("loading")
            for index in 0 ..< count {
                let webView = self.makeWebView(configuration: WKWebViewConfiguration(), popups: wantsPopup && index == 0)
                self.stage.add(webView)
                self.pages.append(webView)
                webView.load(URLRequest(url: URL(string: urls[index % urls.count])!))
            }
            await self.waitForLoads(max: loadMax)
            if wantsPopup, let opener = self.pages.first {
                // A popup the page opens itself (what a sign-in or a target=_blank link does on an agent's page).
                _ = try? await opener.callAsyncJavaScript("window.open('https://en.wikipedia.org/wiki/Paris', '_blank'); return true", arguments: [:], in: nil, contentWorld: .page)
                await self.waitForLoads(max: loadMax)
            }
            self.enter("settle")
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self.enter("idle")
            try? await Task.sleep(nanoseconds: UInt64(idle * 1e9))
            self.enter("active")
            let end = Date().addingTimeInterval(active)
            while Date() < end {
                for webView in self.allPages {
                    _ = try? await webView.callAsyncJavaScript("const s = document.scrollingElement || document.documentElement; if (s.scrollTop + innerHeight * 1.8 >= s.scrollHeight) { s.scrollTo(0, 0); } else { s.scrollBy(0, innerHeight * 0.8); } return s.scrollTop", arguments: [:], in: nil, contentWorld: .page)
                }
                self.scrolls += 1
                self.write()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            self.enter("done")
        }
    }

    private var allPages: [WKWebView] {
        return self.pages + (self.popup.map { [$0] } ?? [])
    }

    private func makeWebView(configuration: WKWebViewConfiguration, popups: Bool) -> WKWebView {
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = LabBrowserViewController.applicationNameForUserAgent
        configuration.allowsInlineMediaPlayback = true
        if popups {
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        }
        let webView = LabWebView(frame: self.stage.view.bounds, configuration: configuration)
        webView.staged = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = self
        webView.uiDelegate = self
        return webView
    }

    private func waitForLoads(max seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if self.allPages.allSatisfy({ self.finished[ObjectIdentifier($0)] != nil || self.failures[ObjectIdentifier($0)] != nil }) {
                return
            }
            self.write()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func enter(_ phase: String) {
        self.phase = phase
        self.phases.append(["phase": phase, "t": Date().timeIntervalSince1970])
        NSLog("LabTasksProbe: %@", phase)
        self.write()
    }

    private func write() {
        let pages: [[String: Any]] = self.allPages.map { webView in
            let id = ObjectIdentifier(webView)
            return [
                "url": webView.url?.absoluteString ?? "",
                "title": webView.title ?? "",
                "loading": webView.isLoading,
                "progress": webView.estimatedProgress,
                "loaded_s": self.finished[id].map { $0.timeIntervalSince(self.started) } ?? NSNull(),
                "error": self.failures[id] ?? NSNull(),
                "popup": webView === self.popup,
                // The page's WebContent process (WebKit SPI, read for the measurement only).
                "webProcess": webView.responds(to: NSSelectorFromString("_webProcessIdentifier")) ? ((webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue ?? -1) : -1
            ]
        }
        let status: [String: Any] = [
            "phase": self.phase,
            "phases": self.phases,
            "pages": pages,
            "scrolls": self.scrolls,
            "stage": [self.stage.view.bounds.width, self.stage.view.bounds.height, self.stage.view.alpha],
            "stageIndex": self.stage.view.superview?.subviews.firstIndex(of: self.stage.view) ?? -1,
            "pid": ProcessInfo.processInfo.processIdentifier
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted]),
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        try? data.write(to: documents.appendingPathComponent("tasks-probe.json"), options: .atomic)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.finished[ObjectIdentifier(webView)] = Date()
        self.write()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.failures[ObjectIdentifier(webView)] = error.localizedDescription
        self.write()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.failures[ObjectIdentifier(webView)] = error.localizedDescription
        self.write()
    }

    /// The popup: WebKit's configuration (so it stays related to its opener), on the stage over the opener.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard self.popup == nil else {
            return nil
        }
        let popup = self.makeWebView(configuration: configuration, popups: false)
        self.stage.add(popup)
        self.popup = popup
        self.write()
        return popup
    }
}
