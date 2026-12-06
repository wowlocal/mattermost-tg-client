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
        // localtest.me subdomains are their own sites.
        XCTAssertEqual(CloudSite.site(ofHost: "lab.localtest.me"), "lab.localtest.me")
        XCTAssertEqual(CloudSite.site(ofHost: "api.lab.localtest.me"), "lab.localtest.me")
        XCTAssertNotEqual(CloudSite.site(ofHost: "a.localtest.me"), CloudSite.site(ofHost: "b.localtest.me"))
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
