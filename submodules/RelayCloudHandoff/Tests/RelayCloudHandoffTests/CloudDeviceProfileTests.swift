import Foundation
import JavaScriptCore
import XCTest
@testable import RelayCloudHandoff

final class CloudDeviceProfileTests: XCTestCase {
    func testReadsOnlyEmulationSettingsAndBoundsLanguages() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
            const navigator = {userAgent:"Relay/1.0",languages:["ru-RU","en","fr","nl","de"], hardwareConcurrency:8};
            const screen = {width:390,height:844}, window = {devicePixelRatio:3};
            const Intl = {DateTimeFormat:()=>({resolvedOptions:()=>({timeZone:"Europe/Amsterdam"})})};
            """)
        let raw = try XCTUnwrap(context.evaluateScript(CloudScripts.deviceProfileExpression)?.toDictionary())
        XCTAssertNil(context.exception)
        XCTAssertEqual(CloudDeviceProfile.collect(raw), .object([
            "ua": .string("Relay/1.0"), "tz": .string("Europe/Amsterdam"),
            "languages": .array(["ru-RU", "en", "fr", "nl"].map(CloudJSON.string)),
            "screen": .object(["width": .number(390), "height": .number(844)]), "dpr": .number(3)
        ]))
    }

    func testOptionalPropertiesCannotBreakStorageDump() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("const navigator = {userAgent:'Test',get languages(){throw Error('unavailable')}}; const Intl = null;")
        let raw = try XCTUnwrap(context.evaluateScript(CloudScripts.deviceProfileExpression)?.toDictionary())
        XCTAssertNil(context.exception)
        XCTAssertEqual(CloudDeviceProfile.collect(raw), .object(["ua": .string("Test")]))
    }

    func testRejectsUnexpectedTypesAndExtraFields() {
        for ua: Any in [false, 0, "", "line\nbreak", String(repeating: "a", count: 400)] {
            XCTAssertNil(CloudDeviceProfile.collect(["ua": ua]))
        }
        let raw: [String: Any] = [
            "ua": "Test", "tz": NSNull(), "languages": ["", 1, "ru\n", false],
            "screen": ["width": "390", "height": 844], "dpr": true, "gl": ["vendor": "unused"]
        ]
        XCTAssertEqual(CloudDeviceProfile.collect(raw), .object(["ua": .string("Test")]))
    }

    func testProfileDeltaOnChangeAndFullSync() {
        var page = CloudPageSnapshot(url: "https://shop.example/", origin: "https://shop.example")
        page.misc["deviceProfile"] = .object(["ua": .string("Relay")])
        let first = CloudDelta.compute(snapshot: page, mirror: CloudShadowMirror(), full: true)
        XCTAssertEqual(first.delta["deviceProfile"], page.misc["deviceProfile"])
        XCTAssertNil(CloudDelta.compute(snapshot: page, mirror: first.mirror, full: false).delta["deviceProfile"])
        XCTAssertEqual(CloudDelta.compute(snapshot: page, mirror: first.mirror, full: true).delta["deviceProfile"], page.misc["deviceProfile"])
        page.misc["deviceProfile"] = .null
        XCTAssertEqual(CloudDelta.compute(snapshot: page, mirror: first.mirror, full: false).delta["deviceProfile"], .null)
    }
}
