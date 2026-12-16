import Foundation
import Testing
@testable import RelayBrowserKit

/// The swipe on the bottom address bar and the order of «Ваши» (docs/relay-browser-ui-v4.md, UI4-1).
struct TabStripTests {
    @Test func newTabsGoToTheEndAndSwitchingNeverReorders() {
        var strip = TabStrip()
        strip.sync(live: ["a"])
        strip.sync(live: ["b", "a"])
        strip.sync(live: ["a", "c", "b"])
        #expect(strip.order == ["a", "b", "c"])
        // Telegram's strip reorders on every minimize; the strip keeps its own order.
        strip.sync(live: ["c", "b", "a"])
        #expect(strip.order == ["a", "b", "c"])
    }

    @Test func aClosedTabLeavesItsPlace() {
        var strip = TabStrip(order: ["a", "b", "c"])
        strip.sync(live: ["a", "c"])
        #expect(strip.order == ["a", "c"])
        #expect(strip.neighbor(of: "a", .next) == .tab("c"))
    }

    @Test func neighbors() {
        let strip = TabStrip(order: ["a", "b", "c"])
        #expect(strip.neighbor(of: "b", .previous) == .tab("a"))
        #expect(strip.neighbor(of: "b", .next) == .tab("c"))
        #expect(strip.neighbor(of: "a", .previous) == TabStrip.Neighbor.none)
    }

    @Test func pastTheLastTabIsANewTabUnlessItIsAStartPageAlready() {
        let strip = TabStrip(order: ["a", "b"])
        #expect(strip.neighbor(of: "b", .next) == .newTab)
        #expect(strip.neighbor(of: "b", .next, currentIsBlank: true) == TabStrip.Neighbor.none)
        // The only tab: a swipe left still opens a new one beside it.
        #expect(TabStrip(order: ["a"]).neighbor(of: "a", .next) == .newTab)
    }

    @Test func aPageOutsideTheStripHasNoNeighbors() {
        // An agent's page the person watches: the swipe walks only the person's own tabs.
        let strip = TabStrip(order: ["a", "b"])
        #expect(strip.neighbor(of: "agent", .next) == TabStrip.Neighbor.none)
        #expect(strip.neighbor(of: "agent", .previous) == TabStrip.Neighbor.none)
    }

    @Test func orderedPutsUnknownIdsLast() {
        let strip = TabStrip(order: ["a", "b", "c"])
        #expect(strip.ordered(["c", "x", "a", "y", "b"]) == ["a", "b", "c", "x", "y"])
    }

    @Test func commitNeedsAThirdOrAFlick() {
        let width = 390.0
        #expect(TabStrip.commits(translation: -100, velocity: -100, width: width) == nil)
        #expect(TabStrip.commits(translation: -140, velocity: 0, width: width) == .next)
        #expect(TabStrip.commits(translation: 140, velocity: 0, width: width) == .previous)
        #expect(TabStrip.commits(translation: -20, velocity: -800, width: width) == .next)
        #expect(TabStrip.commits(translation: 20, velocity: 800, width: width) == .previous)
        // A flick back toward the start cancels even past the distance.
        #expect(TabStrip.commits(translation: -200, velocity: 900, width: width) == nil)
        // A tiny jitter is not a flick.
        #expect(TabStrip.commits(translation: -5, velocity: -900, width: width) == nil)
        #expect(TabStrip.commits(translation: -200, velocity: 0, width: 0) == nil)
    }

    @Test func rubberBandWhereThereIsNoNeighbor() {
        #expect(TabStrip.offset(translation: 80, hasNeighbor: true, width: 390) == 80)
        let banded = TabStrip.offset(translation: 80, hasNeighbor: false, width: 390)
        #expect(banded > 0 && banded < 80)
        let far = TabStrip.offset(translation: -2000, hasNeighbor: false, width: 390)
        #expect(far < 0 && far > -390)
    }

    @Test func swipeUpOpensTheOverview() {
        #expect(TabStrip.opensOverview(translation: -50, velocity: 0))
        #expect(TabStrip.opensOverview(translation: -15, velocity: -900))
        #expect(!TabStrip.opensOverview(translation: -30, velocity: -100))
        #expect(!TabStrip.opensOverview(translation: 40, velocity: 900))
    }

    @Test func aTabBetweenTheStripAndTheNavigationKeepsItsPlace() {
        // Simulator QA, 2026-12-16: while DNS came back from Telegram's strip it was listed nowhere for a moment; a sync
        // then put it last, and the next swipe right from DNS went to DHL.
        var strip = TabStrip(order: ["dns", "dhl"])
        strip.sync(live: ["dhl"], keep: ["dns"])
        #expect(strip.order == ["dns", "dhl"])
        strip.sync(live: ["dhl", "dns"])
        #expect(strip.order == ["dns", "dhl"])
        #expect(strip.neighbor(of: "dns", .previous) == TabStrip.Neighbor.none)
    }

    @Test func neighborsSkipTabsThatCannotBeShown() {
        let strip = TabStrip(order: ["a", "b", "c"])
        #expect(strip.neighbor(of: "c", .previous, among: ["a", "c"]) == .tab("a"))
        #expect(strip.neighbor(of: "a", .next, among: ["a"]) == .newTab)
    }
}
