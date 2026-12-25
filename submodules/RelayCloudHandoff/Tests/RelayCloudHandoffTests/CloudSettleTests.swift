import XCTest
import JavaScriptCore
@testable import RelayCloudHandoff

/// The commit waits for the page's fetch/XHR in flight (a refresh-token rotation under way) before its final storage
/// delta: the sync hooks count them, and CloudScripts.settle waits until none is in flight for a quiet moment.
@MainActor
final class CloudSettleTests: XCTestCase {
    /// A stand-in page in JavaScriptCore: timers on the main queue, fetch and XHR answered after a delay (or never),
    /// and the bits of the DOM the sync hooks touch at install.
    func page() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, value in
            XCTFail("JS: \(value?.toString() ?? "?")")
        }
        let setTimeout: @convention(block) (JSValue, Double) -> Void = { callback, ms in
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, ms) / 1000.0) {
                callback.call(withArguments: [])
            }
        }
        context.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        context.evaluateScript("""
        globalThis.clearTimeout = () => {};
        globalThis.location = {href: 'https://app.example/', origin: 'https://app.example'};
        globalThis.navigator = {};
        globalThis.addEventListener = () => {};
        globalThis.posted = [];
        globalThis.webkit = {messageHandlers: {relayCloudSync: {postMessage: (k) => posted.push(k)}}};
        globalThis.Storage = function () { this.data = new Map(); };
        Storage.prototype.getItem = function (k) { return this.data.get(String(k)) ?? null; };
        Storage.prototype.setItem = function (k,v) { if (k === 'deny') throw Error('unavailable'); this.data.set(String(k),String(v)); };
        Storage.prototype.removeItem = function () {}; Storage.prototype.clear = function () {};
        globalThis.IDBObjectStore = function () {}; IDBObjectStore.prototype.put = function () {};
        globalThis.Cache = function () {}; Cache.prototype.put = function () {return Promise.resolve()};
        globalThis.Headers = function () {};
        // fetch(url, {delay}): answered after delay ms; delay < 0: never.
        globalThis.fetch = (url, init) => new Promise(r => { const d = (init && init.delay) || 0; if (d >= 0) setTimeout(() => r({status: 200}), d); });
        globalThis.XMLHttpRequest = function () { this.listeners = []; };
        XMLHttpRequest.prototype.open = function (m, u) { this.url = u; };
        XMLHttpRequest.prototype.setRequestHeader = function () {};
        XMLHttpRequest.prototype.addEventListener = function (n, f) { if (n === 'loadend') this.listeners.push(f); };
        XMLHttpRequest.prototype.send = function () { const x = this; setTimeout(() => { x.status = 200; x.listeners.forEach(f => f()); }, x.delay || 0); };
        """)
        context.evaluateScript(CloudScripts.syncHooks)
        return context
    }

    func value(_ context: JSContext, _ script: String) -> JSValue? {
        return context.evaluateScript(script)
    }

    func wait(_ what: String, timeout: TimeInterval = 3.0, _ condition: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end {
                XCTFail("timed out: \(what)")
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testPausedWritesOnlyIgnoreIdenticalStorageStringsAndPreserveNativeErrors() async throws {
        let c = try self.page()
        let value = c.evaluateScript("""
        __relayPause(true);
        const area = new Storage();
        area.setItem('test','a'); area.setItem('test','a'); area.setItem('test','b');
        let calls = 0, threw = false;
        area.setItem({toString(){calls++;return 'other'}},22);
        try { area.setItem('deny','value'); } catch (_) { threw = true; }
        new IDBObjectStore().put('x');
        new Cache().put('x');
        [calls,threw,area.getItem('test')].join(':');
        """)
        XCTAssertEqual(value?.toString(), "1:true:b")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(c.evaluateScript("posted.join(',')")?.toString(), "storage,storage,storage,big,cache")
    }

    func testHooksCountRequestsInFlight() async throws {
        let context = try self.page()
        XCTAssertEqual(self.value(context, "__relayInflight()")?.toInt32(), 0)
        self.value(context, "fetch('/token', {delay: 150}); fetch('/never', {delay: -1}); const x = new XMLHttpRequest(); x.delay = 100; x.open('POST', '/refresh'); x.send();")
        XCTAssertEqual(self.value(context, "__relayInflight()")?.toInt32(), 3)
        await self.wait("fetch and XHR answered") { self.value(context, "__relayInflight()")?.toInt32() == 1 }
        // Fenced: a new call is held, not in flight; it goes (and counts) once the page is let go.
        self.value(context, "__relayPause(true); fetch('/later', {delay: 50});")
        XCTAssertEqual(self.value(context, "__relayInflight()")?.toInt32(), 1)
        self.value(context, "__relayPause(false);")
        await self.wait("held call sent") { self.value(context, "__relayInflight()")?.toInt32() == 2 }
        await self.wait("held call answered") { self.value(context, "__relayInflight()")?.toInt32() == 1 }
    }

    func settle(_ context: JSContext, limit: Int, quiet: Int) async -> [String: Any] {
        self.value(context, "globalThis.__settled = null; (async function (limit, quiet) {\n" + CloudScripts.settle + "\n})(\(limit), \(quiet)).then(v => { globalThis.__settled = v; });")
        await self.wait("settle answered", timeout: Double(limit) / 1000.0 + 2.0) { !(self.value(context, "__settled")?.isNull ?? true) }
        return (self.value(context, "__settled")?.toDictionary() as? [String: Any]) ?? [:]
    }

    func testAlreadyIdleAtHideDoesNotNeedBackgroundTimers() async throws {
        let context = try self.page()
        self.value(context, """
        __relayPause(true);
        const hiddenAt = Date.now() + 500;
        Date.now = () => hiddenAt;
        let timerCount = 0;
        setTimeout = () => { timerCount++; };
        """)
        let outcome = await self.settle(context, limit: 600, quiet: 200)
        XCTAssertEqual(outcome["settled"] as? Bool, true)
        XCTAssertEqual(self.value(context, "timerCount")?.toInt32(), 0)
    }

    func testLastCompletedRequestRestartsQuietInterval() async throws {
        let context = try self.page()
        self.value(context, """
        let now = Date.now() + 500;
        Date.now = () => now;
        fetch('/early', {delay: 20});
        const x = new XMLHttpRequest();
        x.open('GET', '/later');
        x.delay = 80;
        x.send();
        __relayPause(true);
        """)
        await self.wait("only the XHR is left") { self.value(context, "__relayInflight()")?.toInt32() == 1 }
        self.value(context, "now += 250")
        await self.wait("both requests answered") { self.value(context, "__relayInflight()")?.toInt32() == 0 }
        XCTAssertTrue(self.value(context, "__relayInflight.idleSince === now")?.toBool() == true)
        self.value(context, "setTimeout = (f, delay) => { now += delay; f(); }")
        let outcome = await self.settle(context, limit: 600, quiet: 200)
        XCTAssertEqual(outcome["settled"] as? Bool, true)
        XCTAssertEqual((outcome["ms"] as? NSNumber)?.intValue, 200)
    }

    /// A refresh under way at the fence: the settle waits for its answer, then for a quiet moment.
    func testSettleWaitsForTheRefreshInFlight() async throws {
        let context = try self.page()
        // In flight before the fence (sent before the pause).
        self.value(context, "fetch('/oauth/token', {delay: 300}); __relayPause(true);")
        let started = Date()
        let result = await self.settle(context, limit: 2000, quiet: 100)
        XCTAssertEqual(result["settled"] as? Bool, true)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.35, "waited for the answer and the quiet moment")
        // A call made after the fence is held: it does not keep the settle waiting.
        self.value(context, "fetch('/held', {delay: 10});")
        let held = await self.settle(context, limit: 2000, quiet: 100)
        XCTAssertEqual(held["settled"] as? Bool, true)
    }

    /// Bounded: a request that never answers ends the wait at the limit, not later.
    func testSettleIsBounded() async throws {
        let context = try self.page()
        self.value(context, "fetch('/stuck', {delay: -1});")
        let started = Date()
        let result = await self.settle(context, limit: 400, quiet: 100)
        XCTAssertEqual(result["settled"] as? Bool, false)
        XCTAssertEqual((result["inflight"] as? NSNumber)?.intValue, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    /// No hooks in the page (no counter): settled after the quiet moment.
    func testSettleWithoutHooks() async throws {
        let context = try XCTUnwrap(JSContext())
        let setTimeout: @convention(block) (JSValue, Double) -> Void = { callback, ms in
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, ms) / 1000.0) {
                callback.call(withArguments: [])
            }
        }
        context.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        let result = await self.settle(context, limit: 1000, quiet: 50)
        XCTAssertEqual(result["settled"] as? Bool, true)
    }
}
