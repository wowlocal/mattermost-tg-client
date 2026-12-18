import Foundation
import Testing
@testable import RelayBrowserKit

/// The floating otter's window geometry (docs/relay-otter.md, OTTER-F1…F4, F13): Telegram's PiP corners and flings,
/// plus the bottom limit per side.
struct RelayOtterGeometryTests {
    /// An iPhone 17 Pro-like overlay: 402×874, status bar 62 (+44 navigation bar), the floating tab bar's top at 780.
    let bounds = RelayOtterGeometry.Bounds(size: CGSize(width: 402, height: 874), top: 106, leftInset: 0, rightInset: 0, bottomLeft: 780, bottomRight: 780)
    let size = CGSize(width: 124, height: 136)

    @Test func windowSizes() {
        // rc-3 defaults (RelayOtterDefaults): about 25 % smaller than the first 124×136 / 148×162.
        #expect(RelayOtterGeometry.windowSize(regular: false, scale: 1.0) == CGSize(width: 96, height: 104))
        #expect(RelayOtterGeometry.windowSize(regular: true, scale: 1.0) == CGSize(width: 112, height: 122))
        #expect(RelayOtterGeometry.windowSize(regular: false, scale: 1.3) == CGSize(width: 125, height: 135))
        #expect(RelayOtterGeometry.windowSize(regular: false, scale: 0.8) == CGSize(width: 77, height: 83))
        // The pinch is clamped.
        #expect(RelayOtterGeometry.windowSize(regular: false, scale: 3.0) == RelayOtterGeometry.windowSize(regular: false, scale: 1.3))
        #expect(RelayOtterGeometry.windowSize(regular: false, scale: 0.1) == RelayOtterGeometry.windowSize(regular: false, scale: 0.8))
    }

    @Test func cornerFrames() {
        let tr = RelayOtterGeometry.frame(.init(corner: .topRight, tucked: false), size: size, bounds: bounds)
        #expect(tr == CGRect(x: 402 - 4 - 124, y: 110, width: 124, height: 136))
        let bl = RelayOtterGeometry.frame(.init(corner: .bottomLeft, tucked: false), size: size, bounds: bounds)
        #expect(bl == CGRect(x: 4, y: 780 - 4 - 136, width: 124, height: 136))
        // Above the tab bar: the window's bottom never passes the limit.
        #expect(bl.maxY <= bounds.bottomLeft - RelayOtterGeometry.margin)
    }

    @Test func safeInsetsOnEachSide() {
        var b = bounds
        b.leftInset = 59
        b.rightInset = 84
        #expect(RelayOtterGeometry.frame(.init(corner: .topLeft, tucked: false), size: size, bounds: b).minX == 63)
        #expect(RelayOtterGeometry.frame(.init(corner: .topRight, tucked: false), size: size, bounds: b).maxX == 314)
    }

    @Test func tuckedLeavesFortyPoints() {
        let left = RelayOtterGeometry.frame(.init(corner: .topLeft, tucked: true), size: size, bounds: bounds)
        #expect(left.maxX == 44)
        let right = RelayOtterGeometry.frame(.init(corner: .bottomRight, tucked: true), size: size, bounds: bounds)
        #expect(right.minX == 358)
        #expect(right.maxY == 776)
    }

    /// rc-3 default: a new otter sits bottom right, above whatever the bottom limit says (the tab bar here), never
    /// over the search field or the first rows under the navigation bar.
    @Test func defaultPlaceIsBottomRightAboveTheTabBar() {
        #expect(RelayOtterGeometry.Place.initial == .init(corner: .bottomRight, tucked: false))
        let small = RelayOtterGeometry.windowSize(regular: false, scale: 1.0)
        let f = RelayOtterGeometry.frame(.initial, size: small, bounds: bounds)
        #expect(f.maxX == CGFloat(398))
        #expect(f.maxY == CGFloat(776))
        #expect(f.minY > bounds.top + 300)
    }

    @Test func hiddenIsOffTheSide() {
        let f = RelayOtterGeometry.frame(.initial, size: size, bounds: bounds, hidden: true)
        #expect(f.minX >= 402)
    }

    /// The composer on the right column only (iPad split): only a right-side window moves up.
    @Test func bottomPerSide() {
        var b = bounds
        b.bottomRight = 500
        let bl = RelayOtterGeometry.frame(.init(corner: .bottomLeft, tucked: false), size: size, bounds: b)
        let br = RelayOtterGeometry.frame(.init(corner: .bottomRight, tucked: false), size: size, bounds: b)
        #expect(bl.maxY == 776)
        #expect(br.maxY == 496)
    }

    @Test func noRoomKeepsTheTop() {
        var b = bounds
        b.bottomRight = 200
        #expect(!RelayOtterGeometry.hasRoom(.bottomRight, size: size, bounds: b))
        #expect(RelayOtterGeometry.hasRoom(.bottomLeft, size: size, bounds: b))
        let br = RelayOtterGeometry.frame(.init(corner: .bottomRight, tucked: false), size: size, bounds: b)
        #expect(br.minY == 110)
    }

    @Test func releaseWithoutVelocityPicksTheQuarter() {
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 80, y: 200), velocity: .zero, bounds: bounds) == (.topLeft, false))
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 300, y: 200), velocity: .zero, bounds: bounds) == (.topRight, false))
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 80, y: 700), velocity: .zero, bounds: bounds) == (.bottomLeft, false))
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 300, y: 700), velocity: .zero, bounds: bounds) == (.bottomRight, false))
        // Slow (under 500 pt/s): still the quarter.
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 300, y: 200), velocity: CGPoint(x: -300, y: 0), bounds: bounds) == (.topRight, false))
    }

    /// The PiP's sectors: from the top right, thrown left → top left, down → bottom right, down-left → bottom left,
    /// right → tucked.
    @Test func flingsFromTopRight() {
        let c = CGPoint(x: 300, y: 200)
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: -1200, y: 0), bounds: bounds) == (.topLeft, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: 0, y: 1200), bounds: bounds) == (.bottomRight, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: -900, y: 900), bounds: bounds) == (.bottomLeft, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: 1200, y: 0), bounds: bounds) == (.topRight, true))
    }

    @Test func flingsFromBottomLeft() {
        let c = CGPoint(x: 80, y: 700)
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: 0, y: -1200), bounds: bounds) == (.topLeft, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: 1200, y: 0), bounds: bounds) == (.bottomRight, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: 900, y: -900), bounds: bounds) == (.topRight, false))
        #expect(RelayOtterGeometry.release(center: c, velocity: CGPoint(x: -1200, y: 0), bounds: bounds) == (.bottomLeft, true))
    }

    @Test func letGoPastTheEdgeTucks() {
        #expect(RelayOtterGeometry.release(center: CGPoint(x: -10, y: 200), velocity: .zero, bounds: bounds) == (.topLeft, true))
        #expect(RelayOtterGeometry.release(center: CGPoint(x: 420, y: 700), velocity: .zero, bounds: bounds) == (.bottomRight, true))
        #expect(RelayOtterGeometry.dragEdgeIsLeft(center: CGPoint(x: -1, y: 0), width: 402) == true)
        #expect(RelayOtterGeometry.dragEdgeIsLeft(center: CGPoint(x: 403, y: 0), width: 402) == false)
        #expect(RelayOtterGeometry.dragEdgeIsLeft(center: CGPoint(x: 200, y: 0), width: 402) == nil)
    }

    /// The bottom limit reads only what is under the window's column.
    @Test func bottomLimitPerSpan() {
        let tabBar = CGRect(x: 20, y: 790, width: 362, height: 64)
        let composer = CGRect(x: 420, y: 1200, width: 600, height: 60)
        let keyboard = CGRect(x: 0, y: 900, width: 1024, height: 400)
        let left = RelayOtterGeometry.span(left: true, width: 148, size: CGSize(width: 1024, height: 1366), leftInset: 0, rightInset: 0)
        let right = RelayOtterGeometry.span(left: false, width: 148, size: CGSize(width: 1024, height: 1366), leftInset: 0, rightInset: 0)
        #expect(RelayOtterGeometry.bottomLimit(span: left, obstructions: [tabBar, composer], screenBottom: 1346) == 790)
        #expect(RelayOtterGeometry.bottomLimit(span: right, obstructions: [tabBar, composer], screenBottom: 1346) == 1200)
        #expect(RelayOtterGeometry.bottomLimit(span: right, obstructions: [tabBar, composer, keyboard], screenBottom: 1346) == 900)
        // Empty and off-screen rects do not count.
        #expect(RelayOtterGeometry.bottomLimit(span: right, obstructions: [.zero, CGRect(x: 0, y: 2000, width: 1024, height: 10)], screenBottom: 1346) == 1346)
    }
}

/// The otter's moods (docs/relay-otter.md, decision 6; OTTER-F10, F11).
struct RelayOtterMoodTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func idleByDefault() {
        let s = RelayOtterMoodState()
        #expect(s.mood(now: t0) == .idle)
        #expect(s.nextChange(now: t0) == nil)
    }

    @Test func stripDrivesThinkingAndNeedsYou() {
        var s = RelayOtterMoodState()
        s.noteStrip(.working, now: t0)
        #expect(s.mood(now: t0) == .thinking)
        s.noteStrip(.needsYou, now: t0)
        #expect(s.mood(now: t0) == .needsYou)
        // «Нужны вы» wins over everything, even a streaming answer.
        s.noteAnswer(now: t0)
        #expect(s.mood(now: t0) == .needsYou)
    }

    @Test func stripDoneBouncesOnce() {
        var s = RelayOtterMoodState()
        s.noteStrip(.working, now: t0)
        s.noteStrip(.done, now: t0.addingTimeInterval(10))
        #expect(s.mood(now: t0.addingTimeInterval(10.1)) == .done)
        #expect(s.nextChange(now: t0.addingTimeInterval(10.1)) == t0.addingTimeInterval(10 + RelayOtterMoodState.stripDoneDuration))
        // As long as the strip's own «✓ Готово».
        #expect(s.mood(now: t0.addingTimeInterval(13)) == .done)
        #expect(s.mood(now: t0.addingTimeInterval(14.5)) == .idle)
        // Still done: no second bounce.
        s.noteStrip(.done, now: t0.addingTimeInterval(14.5))
        #expect(s.mood(now: t0.addingTimeInterval(14.5)) == .idle)
    }

    @Test func typingThinksAndTheAnswerSpeaks() {
        var s = RelayOtterMoodState()
        s.noteTyping(true)
        #expect(s.mood(now: t0) == .thinking)
        s.noteAnswer(now: t0)
        #expect(s.mood(now: t0.addingTimeInterval(1)) == .speaking)
        s.noteTyping(false)
        s.noteAnswer(now: t0.addingTimeInterval(2))
        #expect(s.mood(now: t0.addingTimeInterval(4)) == .speaking)
        #expect(s.nextChange(now: t0.addingTimeInterval(4)) == t0.addingTimeInterval(2 + RelayOtterMoodState.speakingWindow))
        // Stopped streaming: done, then idle.
        #expect(s.mood(now: t0.addingTimeInterval(5)) == .done)
        #expect(s.mood(now: t0.addingTimeInterval(2 + RelayOtterMoodState.speakingWindow + RelayOtterMoodState.doneDuration + 0.1)) == .idle)
    }

    @Test func typingAfterAnAnswerThinksAgain() {
        var s = RelayOtterMoodState()
        s.noteAnswer(now: t0)
        s.noteTyping(true)
        #expect(s.mood(now: t0.addingTimeInterval(3)) == .thinking)
    }

    @Test func progressThinksForAWhile() {
        var s = RelayOtterMoodState()
        s.noteProgress(now: t0)
        #expect(s.mood(now: t0.addingTimeInterval(5)) == .thinking)
        #expect(s.mood(now: t0.addingTimeInterval(7)) == .idle)
        #expect(s.nextChange(now: t0) == t0.addingTimeInterval(RelayOtterMoodState.progressWindow))
    }

    /// rc-3 OTTE-013: a real Hermes turn answers and keeps working a while (progress edits, the strip) — «done» comes
    /// once when the turn ends, not under «thinking» right after the answer.
    @Test func aTurnThatWorksOnAfterItsAnswerEndsDone() {
        var s = RelayOtterMoodState()
        s.noteTyping(true, now: t0)
        s.noteStrip(.working, now: t0)
        s.noteProgress(now: t0.addingTimeInterval(2))
        #expect(s.mood(now: t0.addingTimeInterval(3)) == .thinking)
        s.noteAnswer(now: t0.addingTimeInterval(37))
        #expect(s.mood(now: t0.addingTimeInterval(38)) == .speaking)
        s.noteProgress(now: t0.addingTimeInterval(41))
        // The 2.4 s after the answer are still work: thinking.
        #expect(s.mood(now: t0.addingTimeInterval(42)) == .thinking)
        s.noteTyping(false, now: t0.addingTimeInterval(44))
        s.noteStrip(nil, now: t0.addingTimeInterval(55))
        // The progress window ended at 47, the strip at 55: the turn ends at 55, with its ✓.
        #expect(s.mood(now: t0.addingTimeInterval(55.5)) == .done)
        #expect(s.nextChange(now: t0.addingTimeInterval(55.5)) == t0.addingTimeInterval(55 + RelayOtterMoodState.doneDuration))
        #expect(s.mood(now: t0.addingTimeInterval(55 + RelayOtterMoodState.doneDuration + 0.1)) == .idle)
        // The next turn without an answer ends without a ✓.
        s.noteTyping(true, now: t0.addingTimeInterval(70))
        #expect(s.mood(now: t0.addingTimeInterval(71)) == .thinking)
        s.noteTyping(false, now: t0.addingTimeInterval(72))
        #expect(s.mood(now: t0.addingTimeInterval(72.5)) == .idle)
    }

    @Test func doneComesWhenTheProgressWindowEnds() {
        var s = RelayOtterMoodState()
        s.noteAnswer(now: t0)
        s.noteProgress(now: t0.addingTimeInterval(1))
        #expect(s.mood(now: t0.addingTimeInterval(4)) == .thinking)
        #expect(s.nextChange(now: t0.addingTimeInterval(4)) == t0.addingTimeInterval(1 + RelayOtterMoodState.progressWindow))
        #expect(s.mood(now: t0.addingTimeInterval(1 + RelayOtterMoodState.progressWindow + 0.5)) == .done)
    }

    @Test func forcedMood() {
        var s = RelayOtterMoodState()
        s.forced = .speaking
        #expect(s.mood(now: t0) == .speaking)
    }

    @Test func labels() {
        #expect(RelayOtterMoodState.label(.needsYou, ru: true) == "нужны вы")
        #expect(RelayOtterMoodState.label(.thinking, ru: false) == "thinking")
    }

    /// The setting is in the catalog so the agent can list, read and set it (decision 10).
    @Test func catalogHasTheOtter() {
        let d = RelaySettingsCatalog.descriptor("relay.otter")
        #expect(d?.page == "agent")
        #expect(d?.ru == "Плавающая выдра")
        #expect(d?.en == "Floating Otter")
    }
}
