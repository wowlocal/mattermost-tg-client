import XCTest
import JavaScriptCore
@testable import RelayCloudHandoff

/// The phone's `phoneSignature` carries the signed-in check's generic signals, computed by the same script text the
/// cloud runs (handoff.py's GENERIC_SIGNALS), so the takeover compares like with like.
final class CloudSignatureTests: XCTestCase {
    /// The script is handoff.py's, text for text (read from the repository when it is there).
    func testSameTextAsTheService() throws {
        let handoff = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../infra/relay-cloud-browser/service/handoff.py").standardizedFileURL
        guard let python = try? String(contentsOf: handoff, encoding: .utf8) else {
            throw XCTSkip("handoff.py is not in this checkout")
        }
        func literal(after marker: String) -> String? {
            guard let start = python.range(of: marker), let end = python.range(of: "\"\"\"", range: start.upperBound..<python.endIndex) else {
                return nil
            }
            // A plain Python string: `\\` is one backslash in the script.
            return String(python[start.upperBound..<end.lowerBound]).replacingOccurrences(of: "\\\\", with: "\\")
        }
        XCTAssertEqual(literal(after: "GENERIC_SIGNALS = E.TRANSFER_JS + WAIT + \"\"\""), CloudScripts.genericSignalsSettle + CloudScripts.genericSignalsBody)
        XCTAssertTrue(python.contains("WAIT = \"const sleep = (ms) => new Promise(r => setTimeout(r, ms));\\n\""))
        XCTAssertEqual(CloudScripts.genericSignals, CloudScripts.genericSignalsWait + CloudScripts.genericSignalsSettle + CloudScripts.genericSignalsBody)
    }

    /// Runs the phone's expression against a small stand-in document.
    func signature(text: String, controls: [(text: String, href: String?)], html: String = "<html></html>", title: String = "App", counts: (Int, Int, String?)? = nil) throws -> [String: Any] {
        let context = try XCTUnwrap(JSContext())
        var errors: [String] = []
        context.exceptionHandler = { _, value in
            errors.append(value?.toString() ?? "?")
        }
        let controlsJSON = String(data: try JSONSerialization.data(withJSONObject: controls.map { ["text": $0.text, "href": $0.href ?? NSNull()] as [String: Any] }), encoding: .utf8)!
        let textJSON = String(data: try JSONSerialization.data(withJSONObject: [text, html, title]), encoding: .utf8)!
        var setup = """
        const [bodyText, outer, docTitle] = \(textJSON);
        const controls = \(controlsJSON).map(c => ({innerText: c.text, value: undefined, getAttribute: (n) => n === 'href' ? c.href : null}));
        globalThis.document = {body: {innerText: bodyText}, title: docTitle, readyState: 'complete', documentElement: {outerHTML: outer},
          querySelectorAll: (q) => q === 'a,button,[role=button]' ? controls : []};
        globalThis.__relayT = {pageSignature: () => ({passwordField: false, loginPath: false, path: '/home', host: 'app.example', title: docTitle})};
        """
        if let (failures, calls, last) = counts {
            setup += "globalThis.__relayObs = {counts: () => ({authFailures: \(failures), apiCalls: \(calls), lastAuth: \(last.map { "'\($0)'" } ?? "null")})};\n"
        }
        context.evaluateScript(setup)
        let value = context.evaluateScript(CloudScripts.phoneSignatureExpression)
        XCTAssertEqual(errors, [])
        return try XCTUnwrap(value?.toDictionary() as? [String: Any])
    }

    /// With the observer present and nothing seen yet, the counts are real zeros (and lastAuth null), as the cloud's.
    func testObserverWithNothingSeen() throws {
        let sig = try self.signature(text: "Home", controls: [], counts: (0, 0, nil))
        XCTAssertEqual(sig["authFailures"] as? Int, 0)
        XCTAssertEqual(sig["apiCalls"] as? Int, 0)
        XCTAssertTrue(sig["lastAuth"] is NSNull)
    }

    func testSignedInPage() throws {
        let sig = try self.signature(text: "Welcome back, Ada. Your repositories", controls: [("Profile", "/u/ada"), ("Sign out", "/logout")], counts: (0, 7, "ok"))
        XCTAssertEqual(sig["logoutAffordance"] as? Bool, true)
        XCTAssertEqual(sig["loginAffordance"] as? Bool, false)
        XCTAssertEqual(sig["signedOutText"] as? Bool, false)
        XCTAssertEqual(sig["authFailures"] as? Int, 0)
        XCTAssertEqual(sig["apiCalls"] as? Int, 7)
        XCTAssertEqual(sig["lastAuth"] as? String, "ok")
        XCTAssertTrue(sig["wall"] is NSNull)
        XCTAssertEqual(sig["path"] as? String, "/home", "pageSignature()'s own fields stay")
    }

    func testSignedOutPage() throws {
        let sig = try self.signature(text: "Your session has expired. Please sign in again.", controls: [("Sign in", "/login"), ("Help", "/help")], counts: (2, 3, "denied"))
        XCTAssertEqual(sig["logoutAffordance"] as? Bool, false)
        XCTAssertEqual(sig["loginAffordance"] as? Bool, true)
        XCTAssertEqual(sig["signedOutText"] as? Bool, true)
        XCTAssertEqual(sig["authFailures"] as? Int, 2)
        XCTAssertEqual(sig["lastAuth"] as? String, "denied")
    }

    func testWallAndNoObserver() throws {
        let sig = try self.signature(text: "Checking your browser", controls: [], html: "<html><div id=\"cf-chl-widget\"></div></html>", title: "Just a moment...")
        XCTAssertEqual(sig["wall"] as? String, "cf-chl")
        // No observer: the counts are unknown, so they are not sent (a zero would let one 401 in the cloud refuse).
        XCTAssertNil(sig["authFailures"])
        XCTAssertNil(sig["apiCalls"])
        XCTAssertNil(sig["lastAuth"])
        XCTAssertEqual(sig["logoutAffordance"] as? Bool, false)
    }

    /// Booleans, counts and short codes: none of the page's text is in the signature (besides pageSignature()'s own).
    func testNoPageText() throws {
        let secret = "Balance 12,345.67 for account 9988"
        let sig = try self.signature(text: secret + " Log out", controls: [("Log out " + secret, "/logout")], html: "<html>" + secret + "</html>", counts: (0, 1, "ok"))
        let encoded = String(data: try JSONSerialization.data(withJSONObject: sig), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("12,345"))
        XCTAssertFalse(encoded.contains("9988"))
        XCTAssertEqual(Set(sig.keys), ["passwordField", "loginPath", "path", "host", "title", "authGate", "logoutAffordance", "loginAffordance", "signedOutText", "authFailures", "apiCalls", "lastAuth", "wall"])
    }

    /// A page that throws (no document) gives null, not a failed dump.
    func testRefusedPageIsNull() throws {
        let context = try XCTUnwrap(JSContext())
        let value = context.evaluateScript(CloudScripts.phoneSignatureExpression)
        XCTAssertTrue(value?.isNull ?? false)
    }
}
