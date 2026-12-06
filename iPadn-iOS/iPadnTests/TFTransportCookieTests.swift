import Foundation
import XCTest
import TestFlightKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class TFTransportCookieTests: XCTestCase {
    func testIsolatedConfigurationRemovesEvenAnExplicitSharedJar() {
        let config = TFNet.configuration(mode: .direct, cookieStorage: .shared, acceptCookies: false)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        let session = TFNet.session(mode: .direct, cookieStorage: .shared, acceptCookies: false)
        defer { session.invalidateAndCancel() }
        XCTAssertNil(session.configuration.httpCookieStorage)
        XCTAssertFalse(session.configuration.httpShouldSetCookies)
    }

    func testLegacyConfigurationKeepsSystemDefaultPolicy() {
        let defaults = URLSessionConfiguration.default
        let config = TFNet.configuration(mode: .direct, cookieStorage: .shared)
        XCTAssertTrue(config.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertEqual(config.httpCookieAcceptPolicy, defaults.httpCookieAcceptPolicy)
        XCTAssertEqual(config.httpShouldSetCookies, defaults.httpShouldSetCookies)
        let accepting = TFNet.configuration(mode: .direct, cookieStorage: .shared, acceptCookies: true)
        XCTAssertEqual(accepting.httpCookieAcceptPolicy, .always)
    }

    func testActualURLSessionDoesNotSendOrStoreCookiesWhenIsolated() async throws {
        // Reserved host + URLProtocol: no DNS, Apple endpoint, or real account.
        let url = URL(string: "https://tf-cookie-fixture.invalid/session")!
        let shared = HTTPCookieStorage.shared
        let foreign = try XCTUnwrap(HTTPCookie(properties: [
            .name: "tf_foreign_fixture", .value: "fixture", .domain: url.host!, .path: "/"
        ]))
        shared.setCookie(foreign)
        defer {
            for cookie in shared.cookies ?? [] where cookie.domain == url.host! {
                shared.deleteCookie(cookie)
            }
        }
        let config = TFNet.configuration(mode: .direct, cookieStorage: shared, acceptCookies: false)
        config.protocolClasses = [TFIsolatedCookieProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(for: URLRequest(url: url))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "no-cookie")
        XCTAssertFalse((shared.cookies ?? []).contains { $0.name == "tf_response_fixture" && $0.domain == url.host! })
        XCTAssertTrue((shared.cookies ?? []).contains { $0.name == foreign.name && $0.domain == foreign.domain })
    }
}

private final class TFIsolatedCookieProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = request.value(forHTTPHeaderField: "Cookie") == nil ? "no-cookie" : "unexpected-cookie"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Set-Cookie": "tf_response_fixture=fixture; Path=/", "Content-Type": "text/plain"
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
