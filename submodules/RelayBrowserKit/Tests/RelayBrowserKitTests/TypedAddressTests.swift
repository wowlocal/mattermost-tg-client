import Foundation
import Testing
@testable import RelayBrowserKit

/// QA B7: a local address typed without a scheme opened as https and failed silently.
struct TypedAddressTests {
    @Test func localAddressesOpenOverHTTP() {
        #expect(TypedAddress.opensOverHTTP("127.0.0.1:8895/dns.html"))
        #expect(TypedAddress.opensOverHTTP("192.168.1.1"))
        #expect(TypedAddress.opensOverHTTP("localhost:3000"))
        #expect(TypedAddress.opensOverHTTP("LOCALHOST"))
        #expect(TypedAddress.opensOverHTTP("10.0.0.5/admin"))
        #expect(TypedAddress.opensOverHTTP("172.20.1.1:8080"))
        #expect(TypedAddress.opensOverHTTP("printer.local"))
        #expect(TypedAddress.opensOverHTTP("127.0.0.1?x=1"))
        #expect(TypedAddress.opensOverHTTP("localhost#a"))
    }

    @Test func everythingElseKeepsTelegramsHTTPS() {
        #expect(!TypedAddress.opensOverHTTP("dns-shop.ru"))
        #expect(!TypedAddress.opensOverHTTP("1.2.3"))
        #expect(!TypedAddress.opensOverHTTP("300.1.1.1"))
        #expect(!TypedAddress.opensOverHTTP("8.8.8.8"))
        #expect(!TypedAddress.opensOverHTTP("172.32.0.1"))
        #expect(!TypedAddress.opensOverHTTP(".local"))
        #expect(!TypedAddress.opensOverHTTP("https://127.0.0.1"))
        #expect(!TypedAddress.opensOverHTTP("localhost.example.com"))
        #expect(!TypedAddress.opensOverHTTP("rtx 5070"))
        #expect(!TypedAddress.opensOverHTTP(""))
    }
}
