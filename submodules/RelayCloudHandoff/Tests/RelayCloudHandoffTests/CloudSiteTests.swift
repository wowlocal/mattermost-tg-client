import XCTest
@testable import RelayCloudHandoff

final class CloudSiteTests: XCTestCase {
    func testRegistrableDomains() {
        XCTAssertEqual(CloudSite.site(ofHost: "github.com"), "github.com")
        XCTAssertEqual(CloudSite.site(ofHost: "api.github.com"), "github.com")
        XCTAssertEqual(CloudSite.site(ofHost: "WWW.Example.COM."), "example.com")
        XCTAssertEqual(CloudSite.site(ofHost: "a.b.flights.example"), "flights.example")
        XCTAssertEqual(CloudSite.site(ofHost: "www.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(CloudSite.site(ofHost: "bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(CloudSite.site(ofHost: "shop.example.com.au"), "example.com.au")
        XCTAssertEqual(CloudSite.site(ofHost: "alice.github.io"), "alice.github.io")
        XCTAssertEqual(CloudSite.site(ofHost: "docs.alice.github.io"), "alice.github.io")
        XCTAssertEqual(CloudSite.site(ofHost: "github.io"), "github.io")
        XCTAssertEqual(CloudSite.site(ofHost: "my-app.vercel.app"), "my-app.vercel.app")
    }

    func testLabRules() {
        // The wire's example.
        XCTAssertEqual(CloudSite.site(ofHost: "lab.127.0.0.1.sslip.io"), "127.0.0.1.sslip.io")
        XCTAssertEqual(CloudSite.site(ofHost: "a.b.127.0.0.1.sslip.io"), "127.0.0.1.sslip.io")
        XCTAssertEqual(CloudSite.site(ofHost: "127.0.0.1.sslip.io"), "127.0.0.1.sslip.io")
        XCTAssertEqual(CloudSite.site(ofHost: "gitea.10.0.0.5.nip.io"), "10.0.0.5.nip.io")
        // Dashed IPs: the last 3 labels.
        XCTAssertEqual(CloudSite.site(ofHost: "lab.127-0-0-1.sslip.io"), "127-0-0-1.sslip.io")
        XCTAssertEqual(CloudSite.site(ofHost: "x.192-168-1-2.nip.io"), "192-168-1-2.nip.io")
        // Two lab IPs are two sites.
        XCTAssertNotEqual(CloudSite.site(ofHost: "a.127.0.0.1.sslip.io"), CloudSite.site(ofHost: "a.127.0.0.2.sslip.io"))
        // localtest.me and its subdomains are one site, as the plugin's siteOfHost says.
        XCTAssertEqual(CloudSite.site(ofHost: "lab.localtest.me"), "localtest.me")
        XCTAssertEqual(CloudSite.site(ofHost: "a.lab.localtest.me"), "localtest.me")
        XCTAssertEqual(CloudSite.site(ofHost: "localtest.me"), "localtest.me")
        XCTAssertEqual(CloudSite.site(ofHost: "a.localtest.me"), CloudSite.site(ofHost: "b.localtest.me"))
        // Plain IPs and single labels are their own sites.
        XCTAssertEqual(CloudSite.site(ofHost: "127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(CloudSite.site(ofHost: "10.1.2.3"), "10.1.2.3")
        XCTAssertEqual(CloudSite.site(ofHost: "[::1]"), "::1")
        XCTAssertEqual(CloudSite.site(ofHost: "localhost"), "localhost")
        XCTAssertEqual(CloudSite.site(ofHost: "app.localhost"), "localhost")
        XCTAssertEqual(CloudSite.site(ofHost: "app-127-0-0-1.sslip.io"), "app-127-0-0-1.sslip.io")
        // Not an IP: 256 is no octet.
        XCTAssertEqual(CloudSite.site(ofHost: "a.256.0.0.1"), "0.1")
    }

    func testSiteOfURL() {
        XCTAssertEqual(CloudSite.site(of: URL(string: "https://lab.127.0.0.1.sslip.io:8443/x")!), "127.0.0.1.sslip.io")
        XCTAssertEqual(CloudSite.site(of: URL(string: "http://127.0.0.1:8080/")!), "127.0.0.1")
        XCTAssertNil(CloudSite.site(of: URL(string: "relayapp://app/index.html")!))
        XCTAssertNil(CloudSite.site(of: URL(string: "about:blank")!))
        XCTAssertEqual(CloudSite.origin(of: URL(string: "https://a.example.com:8443/p?q")!), "https://a.example.com:8443")
        XCTAssertEqual(CloudSite.origin(of: URL(string: "https://a.example.com/p")!), "https://a.example.com")
    }

    func testCookieMatchAndKey() {
        XCTAssertTrue(CloudSite.matches(cookieDomain: ".example.com", host: "www.example.com"))
        XCTAssertTrue(CloudSite.matches(cookieDomain: "example.com", host: "example.com"))
        XCTAssertFalse(CloudSite.matches(cookieDomain: "example.com", host: "notexample.com"))
        XCTAssertEqual(CloudSite.cookieKey(name: "SID", domain: ".Example.com", path: nil), "sid|example.com|/")
    }

    /// The plugin's `siteOfHost` (infra/relay-browser/server/cloud.go), host by host: the phone keys routes, the lease
    /// and the filter on the same site the plugin does.
    func testSameSiteAsThePlugin() {
        let table: [(String, String)] = [
            // The lab's hosts.
            ("lab.127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            ("a.lab.127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            ("idp.127.0.0.1.nip.io", "127.0.0.1.nip.io"),
            ("lab.localtest.me", "localtest.me"),
            ("a.lab.localtest.me", "localtest.me"),
            ("idp.localtest.me", "localtest.me"),
            // The docker beds.
            ("gitea.127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            ("keycloak.127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            ("juice.127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            ("127.0.0.1.sslip.io", "127.0.0.1.sslip.io"),
            // Not a dotted IP under the service: the last 3 labels.
            ("app-127-0-0-1.sslip.io", "app-127-0-0-1.sslip.io"),
            ("x.app-127-0-0-1.sslip.io", "app-127-0-0-1.sslip.io"),
            ("x.sslip.io", "x.sslip.io"),
            // Go's ParseIP takes no leading zeros: 01.0.0.1 is no IP.
            ("a.01.0.0.1.sslip.io", "1.sslip.io"),
            // IPs, localhost.
            ("127.0.0.1", "127.0.0.1"),
            ("[::1]", "::1"),
            ("localhost", "localhost"),
            ("a.b.localhost", "localhost"),
            ("LAB.127.0.0.1.SSLIP.IO.", "127.0.0.1.sslip.io"),
            // The public suffix list's answers.
            ("github.com", "github.com"),
            ("gist.github.com", "github.com"),
            ("alice.github.io", "alice.github.io"),
            ("www.bbc.co.uk", "bbc.co.uk"),
            ("intranet", "intranet"),
        ]
        for (host, site) in table {
            XCTAssertEqual(CloudSite.site(ofHost: host), site, host)
        }
    }

    func testPublicSuffixes() {
        for domain in ["com", ".com", "uk", "co.uk", ".co.uk", "github.io", ".github.io", "sslip.io", ".nip.io", "localhost", "", "."] {
            XCTAssertTrue(CloudSite.isPublicSuffix(domain), domain)
        }
        for domain in ["github.com", ".github.com", "bbc.co.uk", "alice.github.io", "127.0.0.1.sslip.io", ".127.0.0.1.sslip.io", "localtest.me", ".localtest.me", "127.0.0.1", "::1"] {
            XCTAssertFalse(CloudSite.isPublicSuffix(domain), domain)
        }
    }

    /// The review's case: a host in play ending in `.com` made `.com` itself pass, so a mailbox could set a cookie on
    /// every .com site on the phone.
    func testFilterRefusesPublicSuffixCookies() {
        let filter = CloudImportFilter(sites: ["github.com"], hosts: ["github.com", "accounts.google.com"])
        XCTAssertFalse(filter.allows(cookieDomain: ".com"))
        XCTAssertFalse(filter.allows(cookieDomain: "com"))
        XCTAssertTrue(filter.allows(cookieDomain: ".google.com"), "the identity provider's parent domain (a main-frame redirect host)")
        XCTAssertFalse(filter.allows(cookieDomain: ".youtube.com"))
        let uk = CloudImportFilter(sites: ["bbc.co.uk"], hosts: ["www.bbc.co.uk"])
        XCTAssertTrue(uk.allows(cookieDomain: ".bbc.co.uk"))
        XCTAssertFalse(uk.allows(cookieDomain: ".co.uk"))
        XCTAssertFalse(uk.allows(cookieDomain: "co.uk"))
        let pages = CloudImportFilter(sites: ["alice.github.io"], hosts: ["alice.github.io"])
        XCTAssertTrue(pages.allows(cookieDomain: "alice.github.io"))
        XCTAssertFalse(pages.allows(cookieDomain: ".github.io"))
        // The lab keeps working.
        let lab = CloudImportFilter(sites: ["127.0.0.1.sslip.io"], hosts: ["lab.127.0.0.1.sslip.io", "idp.127.0.0.1.nip.io"])
        XCTAssertTrue(lab.allows(cookieDomain: ".127.0.0.1.sslip.io"))
        XCTAssertTrue(lab.allows(cookieDomain: "a.lab.127.0.0.1.sslip.io"))
        XCTAssertTrue(lab.allows(cookieDomain: "idp.127.0.0.1.nip.io"))
        XCTAssertTrue(lab.allows(cookieDomain: ".127.0.0.1.nip.io"))
        XCTAssertFalse(lab.allows(cookieDomain: ".sslip.io"))
        XCTAssertFalse(lab.allows(cookieDomain: ".nip.io"))
        XCTAssertFalse(lab.allows(cookieDomain: ".127.0.0.2.sslip.io"))
        let localtest = CloudImportFilter(sites: ["localtest.me"], hosts: ["lab.localtest.me"])
        XCTAssertTrue(localtest.allows(cookieDomain: ".localtest.me"))
        XCTAssertTrue(localtest.allows(cookieDomain: "a.lab.localtest.me"))
        XCTAssertFalse(localtest.allows(cookieDomain: ".me"))
        // A single-label host: only its own host-only cookie.
        let local = CloudImportFilter(sites: ["localhost"], hosts: ["localhost"])
        XCTAssertTrue(local.allows(cookieDomain: "localhost"))
        XCTAssertFalse(local.allows(cookieDomain: ".localhost"))
        XCTAssertFalse(local.allows(cookieDomain: "intranet"))
    }

    /// The upload's hosts: the main frame's, never an iframe's or a script's; recomputed (it does not only grow).
    func testPhoneOnlyRedirectIsExcludedEvenOnTheWayBackToAnotherSite() {
        let deny: Set<String> = ["private.example"]
        let urls = ["https://auth.private.example/account", "https://id.public.example/ok", "https://app.test.org/"]
        let history = CloudHostsInPlay.allowedHistory(urls, excluding: deny)
        XCTAssertEqual(history, Array(urls.dropFirst()))
        let hosts = CloudHostsInPlay.hosts(current: "app.test.org", visited: ["auth.private.example"], history: urls, excluding: deny)
        XCTAssertEqual(hosts, ["app.test.org", "id.public.example"])
        let filter = CloudImportFilter(sites: ["test.org"], hosts: hosts)
        XCTAssertFalse(filter.allows(cookieDomain: ".private.example"))
        XCTAssertTrue(filter.allows(cookieDomain: ".public.example"))
    }

    func testHostsInPlay() {
        let hosts = CloudHostsInPlay.hosts(current: "App.Example.com", visited: ["a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "accounts.idp.example", "app.example.com"], history: ["https://h1.example/", "about:blank", "relayapp://x/", "https://login.idp.example/sso?x=1"])
        // Only the last 8 visited hosts; non-web history entries are ignored.
        XCTAssertEqual(hosts, ["app.example.com", "a4", "a5", "a6", "a7", "a8", "a9", "accounts.idp.example", "h1.example", "login.idp.example"])
        // Uploaded cookies follow the same filter: the page's site and its main-frame hosts.
        let scope = CloudImportFilter(sites: [CloudSite.site(ofHost: "app.example.com")], hosts: hosts)
        XCTAssertTrue(scope.allows(cookieDomain: ".example.com"))
        XCTAssertTrue(scope.allows(cookieDomain: ".idp.example"))
        XCTAssertFalse(scope.allows(cookieDomain: ".google.com"), "a sign-in iframe's origin is not a host in play")
    }

    func testImportFilter() {
        let filter = CloudImportFilter(sites: ["github.com"], hosts: ["accounts.idp.example"])
        XCTAssertTrue(filter.allows(cookieDomain: ".github.com"))
        XCTAssertTrue(filter.allows(cookieDomain: "api.github.com"))
        XCTAssertTrue(filter.allows(cookieDomain: "accounts.idp.example"))
        XCTAssertTrue(filter.allows(cookieDomain: ".idp.example"), "a parent-domain cookie of a host in play")
        XCTAssertFalse(filter.allows(cookieDomain: ".bank.example"))
        XCTAssertTrue(filter.allows(origin: "https://gist.github.com"))
        XCTAssertTrue(filter.allows(origin: "https://accounts.idp.example"))
        XCTAssertFalse(filter.allows(origin: "https://other.idp.example"))
        XCTAssertFalse(filter.allows(origin: "https://evil.example"))
        XCTAssertTrue(filter.allows(url: "https://github.com/a/b"))
        XCTAssertFalse(filter.allows(url: "javascript:alert(1)"))
        XCTAssertFalse(filter.allows(url: "https://evil.example/"))
    }
}
