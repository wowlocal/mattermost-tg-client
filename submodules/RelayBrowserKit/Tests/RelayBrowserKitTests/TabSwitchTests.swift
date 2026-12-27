import Foundation
import Testing
@testable import RelayBrowserKit

/// «+» and the cards of the tab overview (the owner's report, 2026-12-14: «+» replaced the page on screen instead of
/// opening a new tab beside it).
struct TabSwitchTests {
    let github = TabSwitch.Shown(id: "screen-1", kind: .own)
    let dns = TabSwitch.Shown(id: "vit/dns", kind: .agent)

    @Test func plusKeepsThePageOnScreenAsATab() {
        // The person's page minimizes (it stays in «Ваши»), then the new start page opens; nothing is closed.
        #expect(TabSwitch.plan(shown: [github], target: .newTab) == [.minimize("screen-1"), .openStartPage])
    }

    @Test func plusOverAWatchedAgentPageSendsItBackOffscreen() {
        #expect(TabSwitch.plan(shown: [dns], target: .newTab) == [.unwatch("vit/dns"), .openStartPage])
    }

    @Test func plusWithNothingOnScreenOpensTheStartPage() {
        #expect(TabSwitch.plan(shown: [], target: .newTab) == [.openStartPage])
    }

    @Test func stackedBrowsersAreAllPutAwayTopFirst() {
        // An agent page watched over the person's page (it used to hide the person's page from the overview).
        #expect(TabSwitch.plan(shown: [github, dns], target: .newTab) == [.unwatch("vit/dns"), .minimize("screen-1"), .openStartPage])
    }

    @Test func pickingAnotherOwnTabMinimizesTheShownOne() {
        #expect(TabSwitch.plan(shown: [github], target: .own("screen-2")) == [.minimize("screen-1"), .maximize("screen-2")])
    }

    @Test func pickingTheShownTabDoesNothing() {
        #expect(TabSwitch.plan(shown: [github], target: .own("screen-1")).isEmpty)
        #expect(TabSwitch.plan(shown: [dns], target: .agent("vit/dns")).isEmpty)
    }

    @Test func pickingAShownPageUnderAnotherRevealsIt() {
        // The person's page under a watched agent page: the agent page goes back, the person's stays (no maximize).
        #expect(TabSwitch.plan(shown: [github, dns], target: .own("screen-1")) == [.unwatch("vit/dns")])
    }

    @Test func pickingAnAgentCardPutsThePersonsPageAway() {
        #expect(TabSwitch.plan(shown: [github], target: .agent("vit/mfa")) == [.minimize("screen-1"), .watch("vit/mfa")])
    }

    @Test func aBackgroundTabOpensBesideTheShownPage() {
        #expect(TabSwitch.plan(shown: [github], target: .background("bg:dhl/track")) == [.minimize("screen-1"), .showBackground("bg:dhl/track")])
    }

    @Test func pickingTheTopTabKeepsThePagesUnderIt() {
        // The current card over two own pages, the current agent card over the person's page: nothing is put away.
        let second = TabSwitch.Shown(id: "screen-2", kind: .own)
        #expect(TabSwitch.plan(shown: [github, second], target: .own("screen-2")).isEmpty)
        #expect(TabSwitch.plan(shown: [github, dns], target: .agent("vit/dns")).isEmpty)
        // A page in the middle: only the one over it goes.
        #expect(TabSwitch.plan(shown: [github, second, dns], target: .own("screen-2")) == [.unwatch("vit/dns")])
    }

    @Test func reopeningAClosedTabKeepsThePageOnScreenAsATab() {
        // Browser UI v4 (UI4-4): like «+», the page on screen minimizes first, then the closed page opens beside it.
        #expect(TabSwitch.plan(shown: [github], target: .reopen("https://dns-shop.ru/")) == [.minimize("screen-1"), .openPage("https://dns-shop.ru/")])
        #expect(TabSwitch.plan(shown: [], target: .reopen("https://dns-shop.ru/")) == [.openPage("https://dns-shop.ru/")])
    }
}
