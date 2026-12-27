import XCTest
import JavaScriptCore
@testable import RelayAppsCore

/// A snapshot page (a bot's offscreen look, a past-the-cap tile's picture, a Hub card's run) shares the app's website
/// data store with the person's live pages: its storage writes stay in an overlay, and a `relay.browse` it does not
/// run is logged as a skip (vitalik review 2026-12-21, «Прогресс»: a snapshot saved «нет связи» over the live data).
@MainActor
final class SnapshotStorageTests: XCTestCase {
    /// The overlay script over a fake `localStorage` holding `real`; returns the context and the fake store.
    private func context(real: [String: String]) -> (JSContext, JSValue) {
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JS: \(exception?.toString() ?? "?")")
        }
        context.evaluateScript("""
        var window = this;
        function fake(initial) {
          var data = initial;
          return { data: data,
            getItem: function (k) { return Object.prototype.hasOwnProperty.call(data, k) ? data[k] : null; },
            setItem: function (k, v) { data[k] = String(v); },
            removeItem: function (k) { delete data[k]; },
            clear: function () { for (var k in data) delete data[k]; },
            key: function (i) { return Object.keys(data)[i] || null; },
            get length() { return Object.keys(data).length; } };
        }
        """)
        let realStore = context.evaluateScript("var realLocal = fake(\(Self.json(real))); var realSession = fake({}); window.localStorage = realLocal; window.sessionStorage = realSession; realLocal")!
        context.evaluateScript(RelayAppPage.snapshotStorageScript)
        return (context, realStore)
    }

    private static func json(_ value: [String: String]) -> String {
        return String(data: try! JSONSerialization.data(withJSONObject: value), encoding: .utf8)!
    }

    func testReadsSeeTheAppsStorageAndWritesStayInTheSnapshot() {
        let (context, real) = self.context(real: ["progress.state.v2": "{\"a\":{\"ok\":true}}", "theme": "dark"])
        XCTAssertEqual(context.evaluateScript("window.__relaySnapshotStorage")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("localStorage.getItem('progress.state.v2')")?.toString(), "{\"a\":{\"ok\":true}}")
        context.evaluateScript("localStorage.setItem('progress.state.v2', '{\"a\":{\"ok\":false}}'); localStorage.setItem('new', 1)")
        XCTAssertEqual(context.evaluateScript("localStorage.getItem('progress.state.v2')")?.toString(), "{\"a\":{\"ok\":false}}", "the snapshot reads its own write")
        XCTAssertEqual(context.evaluateScript("localStorage.getItem('new')")?.toString(), "1")
        XCTAssertEqual(real.forProperty("data")?.forProperty("progress.state.v2")?.toString(), "{\"a\":{\"ok\":true}}", "the app's storage is untouched")
        XCTAssertTrue(real.forProperty("data")?.forProperty("new")?.isUndefined ?? false)
        XCTAssertEqual(context.evaluateScript("localStorage.length")?.toInt32(), 3)
        context.evaluateScript("localStorage.removeItem('theme')")
        XCTAssertTrue(context.evaluateScript("localStorage.getItem('theme')")?.isNull ?? false)
        XCTAssertEqual(real.forProperty("data")?.forProperty("theme")?.toString(), "dark")
        context.evaluateScript("localStorage.clear()")
        XCTAssertTrue(context.evaluateScript("localStorage.getItem('progress.state.v2')")?.isNull ?? false)
        XCTAssertEqual(context.evaluateScript("localStorage.length")?.toInt32(), 0)
        XCTAssertEqual(real.forProperty("length")?.toInt32(), 2, "clear() never reached the app's storage")
        context.evaluateScript("sessionStorage.setItem('s', 'x')")
        XCTAssertTrue(context.evaluateScript("realSession.getItem('s')")?.isNull ?? false)
    }

    func testTheOverlayIsAStorageForPropertyAccessToo() {
        // Review: apps read storage as an object (JSON.parse(localStorage.state), k in localStorage, Object.keys).
        let (context, real) = self.context(real: ["state": "{\"n\":1}", "theme": "dark"])
        XCTAssertEqual(context.evaluateScript("JSON.parse(localStorage.state).n")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("localStorage['theme']")?.toString(), "dark")
        XCTAssertEqual(context.evaluateScript("'state' in localStorage")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("'nope' in localStorage")?.toBool(), false)
        XCTAssertTrue(context.evaluateScript("localStorage.nope")?.isUndefined ?? false)
        XCTAssertEqual(context.evaluateScript("Object.keys(localStorage).sort().join(',')")?.toString(), "state,theme")
        context.evaluateScript("localStorage.state = '{\"n\":2}'; delete localStorage.theme")
        XCTAssertEqual(context.evaluateScript("localStorage.getItem('state')")?.toString(), "{\"n\":2}")
        XCTAssertTrue(context.evaluateScript("localStorage.getItem('theme')")?.isNull ?? false)
        XCTAssertEqual(context.evaluateScript("var ks = []; for (var k in localStorage) ks.push(k); ks.join(',')")?.toString(), "state")
        XCTAssertEqual(real.forProperty("data")?.forProperty("state")?.toString(), "{\"n\":1}", "the app's storage is untouched")
        XCTAssertEqual(real.forProperty("data")?.forProperty("theme")?.toString(), "dark")
        XCTAssertEqual(context.evaluateScript("typeof localStorage.setItem")?.toString(), "function")
    }

    func testABrowseASnapshotDoesNotRunIsLoggedAsASkip() throws {
        let body = try JSONSerialization.data(withJSONObject: ["url": "http://host.tail.ts.net:8922/", "fn": "() => 1"])
        let entry = try XCTUnwrap(RelayAppSchemeHandler.snapshotRefusalEntry(path: "/__relay/browse", body: body, origin: "snapshot"))
        XCTAssertEqual(entry.kind, "browse")
        XCTAssertEqual(entry.code, "snapshot")
        XCTAssertEqual(entry.origin, "snapshot")
        XCTAssertEqual(entry.url, "http://host.tail.ts.net:8922/")
        XCTAssertTrue(entry.message?.hasPrefix("skip: snapshot (offscreen render)") ?? false)
        XCTAssertNil(RelayAppSchemeHandler.snapshotRefusalEntry(path: "/__relay/agent", body: nil, origin: "snapshot"))
        XCTAssertNil(RelayAppSchemeHandler.snapshotRefusalEntry(path: "/__relay/browse/close", body: nil, origin: "snapshot"))
    }
}
