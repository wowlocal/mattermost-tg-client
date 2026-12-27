import Foundation
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Gepetto's page observation (`Vendor/PageScript.swift`, with `PageScriptExtras`) on any `WKWebView`, here the in-app browser's own. The
/// script lives in a private content world: the page shares the DOM with it but cannot read or rewrite it, and what
/// the agent is told (URL, elements, blockers) comes from this code, not from the page.
@MainActor
public final class AgentPage {
    public let webView: WKWebView
    static let contentWorld = WKContentWorld.world(name: "relay-agent")

    /// Ends a wait for a load early (a sign-in dialog the person must answer stands in front of it).
    public var stopWaiting: (() -> Bool)?

    public init(webView: WKWebView) {
        self.webView = webView
    }

    // MARK: Script

    /// How long the page may take to answer one call, counting only time the app is active. A page whose
    /// JavaScript is stuck (a busy loop) never answers: after this the page counts as frozen and every later call
    /// fails at once.
    static let answerTimeout: TimeInterval = 10.0
    /// How long a look at a loading page waits (`evaluate(probe:)`).
    static let probeTimeout: TimeInterval = 2.0

    /// Whether the app is in the foreground and active (the host sets it; the module has no UIApplication). While it
    /// is not, the system suspends the page and the main queue, so the watchdogs do not count that time.
    public static var isAppActive: () -> Bool = { true }

    /// The page stopped answering; the executor closes the browser (`page_frozen`).
    public internal(set) var isFrozen = false

    /// `probe`: a look while the page loads (docs/relay-browser-speed.md): it waits at most `probeTimeout` and an
    /// unanswered one is only "no answer", never a frozen page (a document being replaced may drop the evaluation).
    private func evaluate(_ script: String, probe: Bool = false) async throws -> Any? {
        if self.isFrozen {
            throw AgentPageError.frozen
        }
        let answer: Result<Any, Error>? = await withCheckedContinuation { continuation in
            let once = Once()
            let watchdog = ForegroundWatchdog(seconds: probe ? AgentPage.probeTimeout : AgentPage.answerTimeout) {
                once { continuation.resume(returning: nil) }
            }
            self.webView.evaluateJavaScript(script, in: nil, in: AgentPage.contentWorld) { result in
                watchdog.cancel()
                once { continuation.resume(returning: result) }
            }
        }
        guard let answer else {
            if probe {
                return nil
            }
            self.isFrozen = true
            throw AgentPageError.frozen
        }
        let value = try answer.get()
        return value is NSNull ? nil : value
    }

    /// What `awaitAwake` saw: how long it waited, whether a frame came and the page said it was visible, whether the
    /// page's own cap ended its wait, whether the page never answered (`noAnswer`: the native watchdog ended it,
    /// the page's timers too slow to), and a script error (the page had no document to ask).
    public struct WakeReport: Equatable {
        public var waitedMs: Int
        public var frame: Bool
        public var visible: Bool
        public var capped: Bool
        public var noAnswer: Bool = false
        public var error: String? = nil

        public var debugValue: [String: Any] {
            var value: [String: Any] = ["ms": self.waitedMs, "frame": self.frame, "visible": self.visible, "capped": self.capped, "noAnswer": self.noAnswer]
            if let error = self.error {
                value["error"] = error
            }
            return value
        }
    }

    /// The body `awaitAwake` runs (an async function's body, `callAsyncJavaScript`): one animation frame, then
    /// `visibilityState` visible (or its change to visible), or the page's own cap, after which it answers what it saw.
    static let wakeScript = """
    return await new Promise(function (resolve) {
      var t0 = performance.now(), framed = false, done = false, timer = null;
      function finish(capped) {
        if (done) { return; }
        done = true;
        document.removeEventListener('visibilitychange', check);
        if (timer !== null) { clearTimeout(timer); }
        resolve({ frame: framed, visible: document.visibilityState === 'visible', capped: capped, ms: Math.round(performance.now() - t0) });
      }
      function check() { if (framed && document.visibilityState === 'visible') { finish(false); } }
      document.addEventListener('visibilitychange', check);
      requestAnimationFrame(function () { framed = true; check(); });
      timer = setTimeout(function () { finish(true); }, __relayCap);
    });
    """

    /// How much longer than the page's cap the native watchdog waits: the page's own cap answers what it saw (a frame
    /// but still hidden), the watchdog only a page whose timers never ran.
    static let wakeWatchdogMarginMs = 150

    /// A parked agent page (its stage at alpha 0 between commands, PERF-002) was just brought back to 0.01: waits for
    /// one animation frame and `document.visibilityState === 'visible'` before the command acts, so a page WebKit
    /// throttled or hid while parked (suspected on devices, not seen on the simulator) has resumed. The page answers
    /// at its `capMs`; a page that does not (its timers throttled) is let go `wakeWatchdogMarginMs` later. The
    /// command goes on either way.
    public static func awaitAwake(_ webView: WKWebView, capMs: Int = 500) async -> WakeReport {
        let started = Date()
        let answer: Result<Any, Error>? = await withCheckedContinuation { continuation in
            let once = Once()
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(capMs + AgentPage.wakeWatchdogMarginMs) / 1000.0) {
                once { continuation.resume(returning: nil) }
            }
            webView.callAsyncJavaScript(AgentPage.wakeScript, arguments: ["__relayCap": capMs], in: nil, in: AgentPage.contentWorld) { result in
                once { continuation.resume(returning: result) }
            }
        }
        let waited = Int(Date().timeIntervalSince(started) * 1000.0)
        switch answer {
        case nil:
            return WakeReport(waitedMs: waited, frame: false, visible: false, capped: true, noAnswer: true)
        case let .failure(error)?:
            return WakeReport(waitedMs: waited, frame: false, visible: false, capped: false, error: String(describing: error).prefix(200).description)
        case let .success(value)?:
            let seen = value as? [String: Any] ?? [:]
            return WakeReport(waitedMs: waited, frame: seen["frame"] as? Bool ?? false, visible: seen["visible"] as? Bool ?? false, capped: seen["capped"] as? Bool ?? false, error: seen.isEmpty ? "no answer value" : nil)
        }
    }

    /// Installs Gepetto's script and the extras (`PageScriptExtras`) in a document that lacks them (every new document
    /// does: they are not user scripts here, the browser's configuration belongs to BrowserUI). Gepetto's script skips
    /// itself where it is already installed.
    private func installScript() async {
        _ = try? await self.evaluate(PageScript.source + "\n" + PageScriptObserve.source + "\n" + PageScriptExtras.source + "\ntrue;")
    }

    /// What a call answers in a document without the scripts (then they go in and the call runs again).
    static let missingScript = "__relay_agent_missing__"

    /// `NS.<function>(args)` in one round trip to the web content process: the call itself says when the document has
    /// no scripts yet (docs/relay-browser-speed.md; before, every call asked first, which doubled the round trips).
    func call(_ function: String, _ args: [Any] = [], probe: Bool = false) async -> Any? {
        let encoded = args.map { arg -> String in
            guard let data = try? JSONSerialization.data(withJSONObject: [arg], options: [.fragmentsAllowed]), let s = String(data: data, encoding: .utf8) else {
                return "null"
            }
            return String(s.dropFirst().dropLast())
        }
        let ns = "window.\(PageScript.namespace)"
        let script = "(function () { if (typeof \(ns) !== 'object' || !\(ns) || \(ns).extras !== true) { return '\(AgentPage.missingScript)'; } "
            + "var r = \(ns).\(function)(\(encoded.joined(separator: ","))); return r === undefined ? null : r; })()"
        let answer = try? await self.evaluate(script, probe: probe)
        guard (answer as? String) == AgentPage.missingScript else {
            return answer
        }
        await self.installScript()
        let again = try? await self.evaluate(script, probe: probe)
        return (again as? String) == AgentPage.missingScript ? nil : again
    }

    // MARK: Observation

    /// `forAgent`: this observation goes to the agent, so its element numbers become the ones actions resolve
    /// (`PageScriptExtras`); the executor's own looks at the page leave them alone.
    /// `keep`: refs that must be listed (when still in the page) whatever else is: what tap_at reported by ref.
    /// `budgetMs`: the snapshot's time budget (past it, one probe per element and no icon or hint passes).
    public func observe(full: Bool = false, forAgent: Bool = false, keep: [String] = [], budgetMs: Int? = nil) async -> PageSnapshot {
        return await self.readSnapshot(full: full, forAgent: forAgent, keep: keep, budgetMs: budgetMs, structured: false).page
    }

    /// Bundle the extra reads into the same web process call. An older page script can omit either.
    func readSnapshot(full: Bool, forAgent: Bool, keep: [String], budgetMs: Int? = nil, structured: Bool)
        async -> (page: PageSnapshot, blockers: [String]?, sideways: [[String: Any]]?) {
        var options: [String: Any] = [
            "viewportOnly": !full,
            "maxElements": full ? 150 : 80,
            "textMax": full ? 8000 : 2000,
            "includeText": true,
            "forAgent": forAgent
        ]
        if !keep.isEmpty {
            options["keep"] = keep
        }
        if let budgetMs {
            options["budgetMs"] = budgetMs
        }
        if structured {
            options["structured"] = true
            options["clearHighlight"] = true
        }
        if let raw = await self.call("snapshot", [options]) as? [String: Any], let snapshot = PageSnapshot.from(json: raw) {
            return (snapshot, raw["blockers"] as? [String], raw["sideways"] as? [[String: Any]])
        }
        return (PageSnapshot(url: self.webView.url?.absoluteString ?? "", title: self.webView.title ?? "", elements: []), nil, nil)
    }

    public func blockers() async -> [String] {
        return (await self.call("blockers")) as? [String] ?? []
    }

    /// Until the document has loaded and the DOM has been quiet for `quietMs`, or `timeout` passes. Between looks it
    /// sleeps until the quiet window would close (the page says how long, `settleLeft`), at most 120 ms: the same rule
    /// as a fixed 120 ms beat, without overshooting it by up to a beat (docs/relay-browser-speed.md).
    @discardableResult
    public func waitForSettle(quietMs: Int = 350, timeout: TimeInterval = 8.0) async -> Bool {
        let start = Date()
        try? await Task.sleep(nanoseconds: 80_000_000)
        while Date().timeIntervalSince(start) < timeout, !self.isFrozen {
            var pause = 120
            if !self.webView.isLoading {
                let answer = await self.call("settleLeft", [quietMs])
                if let left = answer as? NSNumber {
                    if left.intValue == 0 {
                        return true
                    }
                    if left.intValue > 0 {
                        pause = min(max(left.intValue, AgentPage.settleMinPauseMs), 120)
                    }
                } else if (await self.call("isSettled", [quietMs])) as? Bool == true {
                    // A document whose extras lack settleLeft.
                    return true
                }
            }
            if self.stopWaiting?() == true {
                return false
            }
            try? await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000)
        }
        return false
    }

    /// The shortest sleep between two looks at a page that is not quiet yet.
    static let settleMinPauseMs = 15

    /// Loads `url` and waits for the page (`timeout` for the load, then the settle).
    public func load(_ url: URL, timeout: TimeInterval = 25.0) async {
        let previous = await self.loadState()?.document
        self.webView.load(URLRequest(url: url))
        await self.waitForLoad(timeout: timeout, previousDocument: previous)
    }

    /// The document the page script runs in (a new id in every new document), whether it is parsed, and how long its
    /// DOM has been quiet (ms).
    struct LoadState {
        let document: String
        let parsed: Bool
        let quietMs: Int
    }

    func loadState() async -> LoadState? {
        guard let r = await self.call("loadState", probe: true) as? [String: Any], let document = r["doc"] as? String else {
            return nil
        }
        return LoadState(document: document, parsed: r["parsed"] as? Bool ?? false, quietMs: (r["quiet"] as? NSNumber)?.intValue ?? 0)
    }

    /// The page's state in one cheap call (its document, its own DOM changes, scroll, viewport, address): equal marks
    /// mean nothing on the page moved between them. Nil when the page did not answer.
    public func pageMark() async -> String? {
        return await self.call("pageMark") as? String
    }

    /// A load that has run this long without its load event may end the wait early (docs/relay-browser-speed.md).
    static var slowLoadAfter: TimeInterval = 3.0
    /// ... once its new document is parsed and its DOM has been quiet this long.
    static let slowLoadQuietMs = 1000

    /// Until the page has loaded (`timeout`), then the settle. A slow load ends early: once it has run for
    /// `slowLoadAfter`, a new document (not `previousDocument`, the one shown before) that is parsed and has been quiet for
    /// `slowLoadQuietMs` is the page the agent reads, while its pictures, ads and trackers keep loading (measured: the
    /// load event of profi.ru came 9–36 s after its DOM was ready). A wait that cannot tell the documents apart (nil, or
    /// the new one was already shown) waits for the load event as before.
    func waitForLoad(timeout: TimeInterval, previousDocument: String? = nil) async {
        let start = Date()
        var previous = previousDocument
        // A load that just started may not have flipped isLoading yet.
        while !self.webView.isLoading, Date().timeIntervalSince(start) < 1.0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if previous == nil, self.webView.isLoading {
            // The document shown now: the one being left, unless the new one is in already (then nothing ends early).
            previous = await self.loadState()?.document
        }
        while self.webView.isLoading, Date().timeIntervalSince(start) < timeout {
            if self.stopWaiting?() == true {
                return
            }
            if let previous, Date().timeIntervalSince(start) >= AgentPage.slowLoadAfter, let state = await self.loadState(),
               state.document != previous, state.parsed, state.quietMs >= AgentPage.slowLoadQuietMs {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await self.waitForSettle(timeout: 5.0)
    }

    // MARK: Actions by index

    public struct ActionResult {
        public let ok: Bool
        public let detail: String
        public let error: String?
    }

    private func result(_ raw: Any?, _ keys: [String]) -> ActionResult {
        guard let r = raw as? [String: Any] else {
            return ActionResult(ok: false, detail: "", error: "no result from the page")
        }
        let ok = r["ok"] as? Bool ?? false
        let detail = keys.compactMap { r[$0] as? String }.joined(separator: " ")
        var error = r["error"] as? String
        if !ok, let options = r["options"] as? [String] {
            error = (error ?? "") + " options: " + options.joined(separator: " | ")
        }
        return ActionResult(ok: ok, detail: detail, error: ok ? nil : (error ?? "failed"))
    }

    public func click(_ index: Int) async -> ActionResult { self.result(await self.call("click", [index]), ["text"]) }

    func prepareTap(_ index: Int, label: String) async -> ActionResult {
        return self.result(await self.call("prepareTap", [index, AgentPage.ringColor, label]), [])
    }

    /// What a tap at a point hit (docs/relay-agent-driving.md, D6).
    public struct PointTap {
        public let ok: Bool
        /// `<button> “Add”`, `<div> (icon: plus)`.
        public let what: String
        /// The element tapped when it is a field or a listed control, or the dropdown of a use_select: by ref, since
        /// the observation after the tap renumbers (the executor reports the index it has there).
        public let ref: String?
        /// nothing_there: the nearest listed elements, by ref.
        public let nearRefs: [String]
        /// How far the point was moved onto a listed element (px), 0 when it was on one.
        public let snapped: Int
        /// A text field or editor: `type` with its index types there.
        public let field: Bool
        public let note: String
        /// Why nothing was tapped: stale_screenshot, no_screenshot, not_reachable, nothing_there, use_select,
        /// file_input_blocked, disabled, bad_args.
        public let code: String?
        public let error: String?
    }

    /// What a screenshot for the agent was taken in: the page's state and how its pixels map onto CSS pixels (the
    /// marks' mapping; tap_at maps back with exactly these numbers).
    public struct Screenshot {
        public let jpeg: Data
        public let width: Int
        public let height: Int
        /// The visual viewport's origin in client CSS pixels.
        public let origin: CGPoint
        /// Image pixels per CSS pixel.
        public let scaleX: CGFloat
        public let scaleY: CGFloat
    }

    /// A screenshot tap_at can take points of: its mapping, the page's state when it was taken, and when.
    public struct ScreenshotBinding {
        public let width: Int
        public let height: Int
        public let origin: CGPoint
        public let scaleX: CGFloat
        public let scaleY: CGFloat
        public let state: ViewState
        public let takenAt: Date

        public init(width: Int, height: Int, origin: CGPoint, scaleX: CGFloat, scaleY: CGFloat, state: ViewState, takenAt: Date = Date()) {
            self.width = width
            self.height = height
            self.origin = origin
            self.scaleX = scaleX
            self.scaleY = scaleY
            self.state = state
            self.takenAt = takenAt
        }

        var mapping: [String: Any] {
            return ["ox": Double(self.origin.x), "oy": Double(self.origin.y), "sx": Double(self.scaleX), "sy": Double(self.scaleY)]
        }

        var json: [String: Any] {
            var m = self.mapping
            m["w"] = self.width
            m["h"] = self.height
            m["state"] = ["url": self.state.url, "token": self.state.token, "sx": Double(self.state.scroll.x), "sy": Double(self.state.scroll.y),
                          "vx": Double(self.state.visual.minX), "vy": Double(self.state.visual.minY), "vw": Double(self.state.visual.width),
                          "vh": Double(self.state.visual.height), "actions": self.state.actions] as [String: Any]
            return m
        }
    }

    /// A finger's tap at (`x`, `y`), pixels of the screenshot `shot` describes. The page checks in the same call that
    /// it is still as the screenshot showed it (stale_screenshot otherwise).
    public func tapAt(x: Double, y: Double, shot: ScreenshotBinding) async -> PointTap {
        guard let r = await self.call("tapAt", [x, y, shot.json]) as? [String: Any] else {
            return PointTap(ok: false, what: "", ref: nil, nearRefs: [], snapped: 0, field: false, note: "", code: nil, error: "no result from the page")
        }
        return PointTap(ok: r["ok"] as? Bool ?? false, what: r["what"] as? String ?? "", ref: r["ref"] as? String, nearRefs: r["nearRefs"] as? [String] ?? [],
                        snapped: (r["snapped"] as? NSNumber)?.intValue ?? 0, field: r["field"] as? Bool ?? false,
                        note: r["note"] as? String ?? "", code: r["code"] as? String, error: r["error"] as? String)
    }

    /// The page's state now, as a screenshot records it: a tap_at on a page that moved since is refused.
    public struct ViewState: Equatable {
        public let url: String
        public let token: String
        public let scroll: CGPoint
        public let visual: CGRect
        /// The page script's count of the agent's actions and the person's input (pointer, keys, wheel).
        public let actions: Int

        public init(url: String, token: String, scroll: CGPoint, visual: CGRect, actions: Int = 0) {
            self.url = url
            self.token = token
            self.scroll = scroll
            self.visual = visual
            self.actions = actions
        }

        public func matches(_ other: ViewState) -> Bool {
            return self.url == other.url && self.token == other.token && self.actions == other.actions
                && abs(self.scroll.x - other.scroll.x) <= 2 && abs(self.scroll.y - other.scroll.y) <= 2
                && abs(self.visual.minX - other.visual.minX) <= 2 && abs(self.visual.minY - other.visual.minY) <= 2
                && abs(self.visual.width - other.visual.width) <= 2 && abs(self.visual.height - other.visual.height) <= 2
        }
    }

    public func viewState() async -> ViewState? {
        guard let r = await self.call("viewState") as? [String: Any] else {
            return nil
        }
        func num(_ key: String) -> CGFloat { CGFloat((r[key] as? NSNumber)?.doubleValue ?? 0) }
        return ViewState(url: r["url"] as? String ?? "", token: r["token"] as? String ?? "", scroll: CGPoint(x: num("sx"), y: num("sy")),
                         visual: CGRect(x: num("vx"), y: num("vy"), width: num("vw"), height: num("vh")), actions: (r["actions"] as? NSNumber)?.intValue ?? 0)
    }

    /// Rings the element at a point (before a `tap_at`, as before a tap by index).
    public func highlightAt(x: Double, y: Double, shot: ScreenshotBinding, label: String = "") async {
        _ = await self.call("highlightAt", [x, y, shot.mapping, AgentPage.ringColor, label])
    }
    public func hover(_ index: Int) async -> ActionResult { self.result(await self.call("hover", [index]), ["text"]) }
    public func select(_ index: Int, value: String) async -> ActionResult { self.result(await self.call("select", [index, value]), ["selected"]) }
    public func setChecked(_ index: Int, checked: Bool) async -> ActionResult { self.result(await self.call("setChecked", [index, checked]), ["state"]) }
    public func press(_ key: String) async -> ActionResult { self.result(await self.call("pressKey", [key]), ["target"]) }
    public func scrollIntoView(_ index: Int) async { _ = await self.call("scrollIntoView", [index]) }
    /// Into view only when it is not wholly on screen (taps, typing and hover do this themselves; the ring drawn
    /// before them needs the final position).
    public func reveal(_ index: Int) async { _ = await self.call("reveal", [index]) }

    /// Types into field `index`. Inputs and textareas take it at once (Gepetto). A rich text editor
    /// (contenteditable) gets input events first, then a moment to take them into its own model, then the
    /// browser's editing commands if the text is not there, and a last look a moment later, since an editor may put
    /// its own text back; `detail` then says it was a rich text editor.
    public func type(_ index: Int, text: String, submit: Bool) async -> ActionResult {
        let raw = await self.call("type", [index, text, submit])
        guard let started = raw as? [String: Any], started["rich"] as? Bool == true, started["ok"] as? Bool == true else {
            let r = self.result(raw, ["label"])
            return ActionResult(ok: r.ok, detail: "", error: r.error)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard let finished = await self.call("typeRichFinish", [index, text, submit]) as? [String: Any], finished["ok"] as? Bool == true else {
            return ActionResult(ok: false, detail: "", error: "the editor went away while typing")
        }
        let viaCommands = finished["method"] as? String == "execCommand"
        var shown = finished["shown"] as? String ?? ""
        var landed = finished["landed"] as? Bool ?? false
        if landed, !submit {
            // Enter may rightly clear a field that sends (a chat composer), so only text that stays is checked.
            try? await Task.sleep(nanoseconds: 150_000_000)
            let check = await self.call("richShows", [index, text]) as? [String: Any]
            landed = check?["matches"] as? Bool ?? false
            shown = check?["shown"] as? String ?? shown
        }
        guard landed else {
            return ActionResult(ok: false, detail: "", error: "the rich text editor did not keep the text" + (shown.isEmpty ? "" : "; it shows \"\(shown)\""))
        }
        return ActionResult(ok: true, detail: viaCommands ? "(a rich text editor; it ignored input events, so the text went in with the browser's editing commands)" : "(a rich text editor)", error: nil)
    }

    public func scroll(by dy: Int) async -> (atTop: Bool, atBottom: Bool) {
        let r = (await self.call("scrollBy", [dy])) as? [String: Any] ?? [:]
        return (r["atTop"] as? Bool ?? false, r["atBottom"] as? Bool ?? false)
    }

    /// What one sideways or element scroll did.
    public struct ScrollResult {
        public let ok: Bool
        /// "page" or "container".
        public let scrolled: String
        /// The container's name (`“Featured products”`, `<div>`).
        public let container: String
        public let moved: Int
        public let atStart: Bool
        public let atEnd: Bool
        public let error: String?
    }

    private func scrollResult(_ raw: Any?) -> ScrollResult {
        let r = raw as? [String: Any] ?? [:]
        return ScrollResult(
            ok: r["ok"] as? Bool ?? false,
            scrolled: r["where"] as? String ?? "page",
            container: r["label"] as? String ?? "",
            moved: (r["moved"] as? NSNumber)?.intValue ?? 0,
            atStart: r["atStart"] as? Bool ?? false,
            atEnd: r["atEnd"] as? Bool ?? false,
            error: r["error"] as? String ?? (raw == nil ? "no result from the page" : nil)
        )
    }

    /// Right (`direction` 1) or left (-1): the sideways scroller at the centre of the screen, else the page, else
    /// the sideways scroller nearest to the centre.
    public func scrollSideways(_ direction: Int) async -> ScrollResult {
        return self.scrollResult(await self.call("scrollX", [direction]))
    }

    /// The nearest container of element `index` that can scroll in `direction` (up, down, left, right, top,
    /// bottom), else the page.
    public func scrollContainer(of index: Int, direction: String) async -> ScrollResult {
        return self.scrollResult(await self.call("scrollElement", [index, direction]))
    }

    /// A line for the observation about sideways scrollers on screen with something hidden to a side (a carousel,
    /// a wide table), or nil when there are none. `count` is the number of elements of the last observation.
    public func sidewaysNote(elementCount count: Int) async -> String? {
        return AgentPage.sidewaysNote(await self.call("sideways", [count]) as? [[String: Any]] ?? [])
    }

    static func sidewaysNote(_ list: [[String: Any]]) -> String? {
        let parts = list.compactMap { item -> String? in
            let left = (item["left"] as? NSNumber)?.intValue ?? 0
            let right = (item["right"] as? NSNumber)?.intValue ?? 0
            let sides = [right >= 8 ? "right" : nil, left >= 8 ? "left" : nil].compactMap { $0 }
            guard !sides.isEmpty else { return nil }
            let more = "more to the " + sides.joined(separator: " and ")
            if item["page"] as? Bool == true {
                return "the page itself is wider than the screen (\(more))"
            }
            let indexes = item["indexes"] as? [Int] ?? []
            let name = item["label"] as? String ?? "a row"
            let range = indexes.isEmpty ? "" : (indexes.count == 1 ? " [\(indexes[0])]" : " [\(indexes[0])]–[\(indexes[indexes.count - 1])]")
            let how = indexes.isEmpty ? "scroll {direction: \(sides[0])}" : "scroll {direction: \(sides[0]), index: \(indexes[0])}"
            return "\(name)\(range) has \(more): \(how)"
        }
        return parts.isEmpty ? nil : "SIDEWAYS: " + parts.joined(separator: "; ")
    }

    // MARK: Overlays (what the person sees the agent do)

    /// Where the element of agent index `index` is in the viewport: its top and bottom as fractions of the viewport's
    /// height; nil when the index names no element.
    public func elementSpan(_ index: Int) async -> (top: Double, bottom: Double)? {
        guard let span = await self.call("elementSpan", [index]) as? [NSNumber], span.count == 2 else {
            return nil
        }
        return (span[0].doubleValue, span[1].doubleValue)
    }
    /// The person is typing on this page (a field they focused, or their keys, in the last 4 s): the agent's input
    /// would mix with theirs (docs/relay-agent-offscreen.md, "Focus").
    public func personIsTyping() async -> Bool {
        return await self.call("personTyping") as? Bool ?? false
    }

    /// The person handed the page back or put it away: their recent typing no longer refuses the agent's.
    public func resetPersonInput() async {
        _ = await self.call("personReset")
    }

    /// Whether field `index` shows `text` now, and what it shows (empty for a secret field); nil without the field.
    public func fieldShows(_ index: Int, text: String) async -> (matches: Bool, shown: String)? {
        guard let r = await self.call("fieldShows", [index, text]) as? [String: Any], let matches = r["matches"] as? Bool else {
            return nil
        }
        return (matches, r["shown"] as? String ?? "")
    }
    /// Rings the element and, with a `label`, puts the step beside it (docs/relay-browser-v2.md, 1.5): the person sees
    /// what the next tap does («Нажимаю «В корзину»»).
    public func highlight(_ index: Int, label: String = "") async { _ = await self.call("highlight", [index, AgentPage.ringColor, label]) }
    /// Takes the ring, its label and the spotlight's dim off the page (the spotlight's ring stays while it is shown).
    public func clearHighlight() async { _ = await self.call("clearHighlight") }
    /// At once, not after the fade (before the bot's own screenshot).
    public func clearHighlightNow() async { _ = await self.call("clearHighlight", ["now"]) }

    /// The agent's colour on the page: the ring and its label (the lab's purple).
    public static let ringColor = "#7B61FF"

    /// "Needs you" (docs/relay-browser-v2.md, 1.4): an orange ring and a dim around field `index`, scrolled into the
    /// middle of the page's view once the page has its new height (the dock under it). False when the index names no
    /// element here (or one in a frame of another site).
    @discardableResult
    public func spotlight(_ index: Int, color: String = "#FF9F0A") async -> Bool {
        return await self.call("relaySpotlight", [index, color]) as? Bool ?? false
    }

    /// The agent's pointer leaves the page (the person has it).
    public func hidePointer() async { _ = await self.call("relayHidePointer") }

    /// Takes the spotlight off.
    public func clearSpotlight() async { _ = await self.call("relayClearSpotlight") }

    /// Brings the focused field (or the spotlit one) back into view after the page's height changed (the dock, the
    /// keyboard).
    public func revealFocus() async { _ = await self.call("relayRevealFocus") }
    public func showMarks() async { _ = await self.call("showMarks", ["#2AABEE"]) }
    public func hideMarks() async { _ = await self.call("hideMarks") }

    // MARK: Screenshot

    /// The visible page for the agent (docs/relay-agent-driving.md, D6–D7): exactly the viewport's CSS pixels (one
    /// image pixel = one CSS pixel, the space `tap_at` takes), as JPEG; with `marks`, a thin box and an index badge
    /// for each element of that observation that is on screen, drawn on the bitmap (the page never sees them).
    public func screenshotForAgent(marks: [PageSnapshot.Element]? = nil, quality: CGFloat = 0.85) async -> Screenshot? {
        #if canImport(UIKit)
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let size = self.webView.bounds.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        let shot: UIImage? = await withCheckedContinuation { continuation in
            self.webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        guard let shot else { return nil }
        // Element frames are client CSS pixels; the screenshot shows the visual viewport (a zoomed-out page, a pinch).
        let viewport = await self.call("viewport") as? [String: Any] ?? [:]
        func num(_ key: String, _ fallback: CGFloat) -> CGFloat { (viewport[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback }
        let visual = CGRect(x: num("x", 0), y: num("y", 0), width: max(1, num("w", size.width)), height: max(1, num("h", size.height)))
        // One scale for both axes: the visual viewport has the web view's aspect unless an inset or the keyboard
        // shortens it, and then the width decides (tap_at maps back the same way through NS.toCss).
        let sx = size.width / visual.width
        let sy = abs(size.height / visual.height - sx) < 0.02 * sx ? size.height / visual.height : sx
        // CSS pixels: the web view's points, unless the page is zoomed (the visual viewport's width differs).
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            shot.draw(in: CGRect(origin: .zero, size: size))
            guard let marks, !marks.isEmpty else { return }
            let cg = context.cgContext
            let palette: [UIColor] = [UIColor(red: 0.16, green: 0.67, blue: 0.93, alpha: 1), UIColor(red: 0.95, green: 0.35, blue: 0.2, alpha: 1),
                                      UIColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1), UIColor(red: 0.6, green: 0.3, blue: 0.85, alpha: 1)]
            for element in marks where element.inView {
                let mapped = CGRect(x: (element.frame.minX - visual.minX) * sx, y: (element.frame.minY - visual.minY) * sy,
                                    width: element.frame.width * sx, height: element.frame.height * sy)
                let frame = mapped.intersection(CGRect(origin: .zero, size: size))
                guard !frame.isNull, frame.width >= 1, frame.height >= 1 else { continue }
                let color = palette[element.index % palette.count]
                cg.setStrokeColor(color.cgColor)
                cg.setLineWidth(1.5)
                cg.stroke(frame.insetBy(dx: 0.75, dy: 0.75))
                let label = "\(element.index)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12, weight: .heavy), .foregroundColor: UIColor.white,
                                                                 .strokeColor: UIColor.black, .strokeWidth: -2.0]
                let textSize = label.size(withAttributes: attributes)
                var badge = CGRect(x: frame.minX, y: frame.minY - textSize.height - 1, width: textSize.width + 4, height: textSize.height + 1)
                // Above a small target (so the badge does not cover the icon), inside a large one; on screen either way.
                if frame.width >= 60 && frame.height >= 30 || badge.minY < 0 {
                    badge.origin.y = frame.minY
                }
                badge.origin.x = min(max(0, badge.minX), size.width - badge.width)
                cg.setFillColor(color.withAlphaComponent(0.9).cgColor)
                cg.fill(badge)
                label.draw(at: CGPoint(x: badge.minX + 2, y: badge.minY), withAttributes: attributes)
            }
        }
        let compressed = await Task.detached(priority: .userInitiated) {
            image.jpegData(compressionQuality: quality)
        }.value
        guard let data = compressed else { return nil }
        return Screenshot(jpeg: data, width: Int(size.width), height: Int(size.height), origin: visual.origin, scaleX: sx, scaleY: sy)
        #elseif canImport(AppKit)
        // macOS (the cloud browser's Mac tier): the same picture, drawn with Core Graphics.
        let configuration = WKSnapshotConfiguration()
        let size = self.webView.bounds.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        configuration.snapshotWidth = NSNumber(value: Double(size.width))
        guard let shot = try? await self.webView.takeSnapshot(configuration: configuration),
              let source = shot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let viewport = await self.call("viewport") as? [String: Any] ?? [:]
        func num(_ key: String, _ fallback: CGFloat) -> CGFloat { (viewport[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback }
        let visual = CGRect(x: num("x", 0), y: num("y", 0), width: max(1, num("w", size.width)), height: max(1, num("h", size.height)))
        let sx = size.width / visual.width
        let sy = abs(size.height / visual.height - sx) < 0.02 * sx ? size.height / visual.height : sx
        let width = Int(size.width), height = Int(size.height)
        guard let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.interpolationQuality = .high
        cg.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let marks, !marks.isEmpty {
            // Core Graphics' origin is bottom-left: flip so frames are the page's top-left coordinates.
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: 1, y: -1)
            let palette: [NSColor] = [NSColor(red: 0.16, green: 0.67, blue: 0.93, alpha: 1), NSColor(red: 0.95, green: 0.35, blue: 0.2, alpha: 1),
                                      NSColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1), NSColor(red: 0.6, green: 0.3, blue: 0.85, alpha: 1)]
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
            for element in marks where element.inView {
                let mapped = CGRect(x: (element.frame.minX - visual.minX) * sx, y: (element.frame.minY - visual.minY) * sy,
                                    width: element.frame.width * sx, height: element.frame.height * sy)
                let frame = mapped.intersection(CGRect(origin: .zero, size: size))
                guard !frame.isNull, frame.width >= 1, frame.height >= 1 else { continue }
                let color = palette[element.index % palette.count]
                cg.setStrokeColor(color.cgColor)
                cg.setLineWidth(1.5)
                cg.stroke(frame.insetBy(dx: 0.75, dy: 0.75))
                let label = "\(element.index)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .heavy), .foregroundColor: NSColor.white,
                                                                 .strokeColor: NSColor.black, .strokeWidth: -2.0]
                let textSize = label.size(withAttributes: attributes)
                var badge = CGRect(x: frame.minX, y: frame.minY - textSize.height - 1, width: textSize.width + 4, height: textSize.height + 1)
                if frame.width >= 60 && frame.height >= 30 || badge.minY < 0 {
                    badge.origin.y = frame.minY
                }
                badge.origin.x = min(max(0, badge.minX), size.width - badge.width)
                cg.setFillColor(color.withAlphaComponent(0.9).cgColor)
                cg.fill(badge)
                label.draw(at: CGPoint(x: badge.minX + 2, y: badge.minY), withAttributes: attributes)
            }
            NSGraphicsContext.current = previous
        }
        guard let image = cg.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else { return nil }
        return Screenshot(jpeg: data, width: width, height: height, origin: visual.origin, scaleX: sx, scaleY: sy)
        #else
        return nil
        #endif
    }

    /// The visible page as JPEG, at most `maxWidth` points wide.
    public func screenshotJPEG(maxWidth: CGFloat = 900.0, quality: CGFloat = 0.7) async -> Data? {
        #if canImport(UIKit)
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        if self.webView.bounds.width > maxWidth {
            configuration.snapshotWidth = NSNumber(value: Double(maxWidth))
        }
        let image: UIImage? = await withCheckedContinuation { continuation in
            self.webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        guard let image else { return nil }
        return await Task.detached(priority: .userInitiated) {
            image.jpegData(compressionQuality: quality)
        }.value
        #elseif canImport(AppKit)
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: Double(min(self.webView.bounds.width, maxWidth)))
        guard let image = try? await self.webView.takeSnapshot(configuration: configuration),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: quality])
        #else
        return nil
        #endif
    }
}

enum AgentPageError: Error {
    /// The page did not answer within `AgentPage.answerTimeout`.
    case frozen
}

/// Calls `fire` once the app has been active for `seconds` since it started (on the main queue). Time in the
/// background or inactive does not count: there WebKit suspends the page and the main queue stops, and on the way
/// back a timer of wall-clock time would fire before the page had a chance to answer, so a page that was merely
/// suspended (the person switched to an authenticator mid-command) would count as frozen and its browser be
/// closed. A gap between two ticks (the app was suspended) counts as one tick at most.
@MainActor
final class ForegroundWatchdog {
    private static let tick: TimeInterval = 0.25
    private let seconds: TimeInterval
    private var fire: (() -> Void)?
    private var counted: TimeInterval = 0.0
    private var last = ProcessInfo.processInfo.systemUptime

    init(seconds: TimeInterval, fire: @escaping () -> Void) {
        self.seconds = seconds
        self.fire = fire
        self.schedule()
    }

    func cancel() {
        self.fire = nil
    }

    private func schedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + ForegroundWatchdog.tick) { [self] in
            MainActor.assumeIsolated {
                self.step()
            }
        }
    }

    private func step() {
        guard let fire = self.fire else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let gap = now - self.last
        self.last = now
        if AgentPage.isAppActive() {
            self.counted += min(gap, 2.0 * ForegroundWatchdog.tick)
        }
        if self.counted >= self.seconds {
            self.fire = nil
            fire()
        } else {
            self.schedule()
        }
    }
}

/// Runs its body once: the first of a callback and a watchdog wins.
final class Once {
    private var done = false

    func callAsFunction(_ body: () -> Void) {
        guard !self.done else { return }
        self.done = true
        body()
    }
}
