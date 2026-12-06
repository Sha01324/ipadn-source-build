import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import iPadn

final class AppProductCatalogTests: XCTestCase {
    private func payload(_ items: [Any] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["data": [["id": "544007664", "type": "apps",
            "attributes": ["name": "Example"],
            "views": ["top-in-app-purchasables": ["data": items]]]]])
    }

    private func item(_ id: Any, name: Any = "Premium", offers: [Any] = []) -> [String: Any] {
        ["id": "numeric-catalog-id-is-not-product-id", "attributes": ["offerName": id, "name": name, "offers": offers]]
    }

    func testRequestUsesRegionRefererAndSelectedPlatform() throws {
        for (platform, expected) in [(AppPlatform.iOS, "iphone"), (.iPadOS, "ipad"), (.macOS, "mac"), (.tvOS, "appletv")] {
            let request = try AppProductCatalog.request(appID: "544007664", country: "US", platform: platform)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://apps.apple.com/us/app/id544007664")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "apps.apple.com")
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(query.first { $0.name == "platform" }?.value, expected)
            XCTAssertEqual(query.first { $0.name == "views" }?.value, "top-in-app-purchasables")
            XCTAssertEqual(request.timeoutInterval, 25)
        }
        let japanese = try AppProductCatalog.request(appID: "1", country: "JP", platform: .iOS)
        XCTAssertTrue(japanese.url!.absoluteString.contains("l=ja"))
        let chinese = try AppProductCatalog.request(appID: "1", country: "CN", platform: .iOS)
        XCTAssertTrue(chinese.url!.absoluteString.contains("l=zh-Hans-CN"))
    }

    func testRequestRejectsUnsafeAppIDsAndRegions() {
        for id in ["", "0", "-1", "1/2", "1?x=2", "１２", "18446744073709551616"] {
            XCTAssertThrowsError(try AppProductCatalog.request(appID: id, country: "US", platform: .iOS))
        }
        for country in ["", "USA", "../us", "u?", "中区", " US"] {
            XCTAssertThrowsError(try AppProductCatalog.request(appID: "1", country: country, platform: .iOS))
        }
    }

    func testParsesPublicOfferNameDeduplicatesAndKeepsOptionalFields() throws {
        let data = try payload([
            item("com.example.monthly", offers: [NSNull(), ["priceFormatted": 99], ["priceFormatted": "$2.99"]]),
            item("com.example.monthly", name: "Duplicate"),
            item("com.example.lifetime", name: NSNull()),
            NSNull(), ["attributes": "bad"], ["attributes": ["name": "No ID"]]
        ])
        let products = try AppProductCatalog.parse(data, appID: "544007664")
        XCTAssertEqual(products, [
            .init(id: "com.example.monthly", name: "Premium", price: "$2.99"),
            .init(id: "com.example.lifetime", name: nil, price: nil)
        ])
    }

    func testUnsafeIDsNeverReachClipboardOutput() throws {
        let invalid: [Any] = ["", "com.example.one\ncom.example.two", " padded", "a\rb", "a\u{2028}b", "a\u{202E}b", 42, NSNull(), String(repeating: "x", count: 256)]
        let data = try payload(invalid.map { item($0) } + [item("com.example.Valid_1-2")])
        let products = try AppProductCatalog.parse(data, appID: "544007664")
        XCTAssertEqual(AppProductCatalog.copiedIDs(products), "com.example.Valid_1-2")
    }

    func testEmptyAndMissingViewsAreNotTransportFailures() throws {
        XCTAssertEqual(try AppProductCatalog.parse(payload(), appID: "544007664"), [])
        let missing = Data(#"{"data":[{"id":"544007664","type":"apps","attributes":{}}]}"#.utf8)
        XCTAssertEqual(try AppProductCatalog.parse(missing, appID: "544007664"), [])
        let otherView = Data(#"{"data":[{"id":"544007664","type":"apps","attributes":{},"views":{}}]}"#.utf8)
        XCTAssertEqual(try AppProductCatalog.parse(otherView, appID: "544007664"), [])
    }

    func testMalformedEnvelopesAndWrongAppAreRejected() throws {
        for text in ["<html>error</html>", "[]", "{}", #"{"data":[]}"#,
                     #"{"data":[{"id":"544007664","type":"apps","attributes":{},"views":null}]}"#,
                     #"{"data":[{"id":"544007664","type":"apps","attributes":{},"views":{"top-in-app-purchasables":{"data":{}}}}]}"#,
                     #"{"data":[{"id":"544007664","type":"apps"}]}"#,
                     #"{"errors":[{}],"data":[]}"#] {
            XCTAssertThrowsError(try AppProductCatalog.parse(Data(text.utf8), appID: "544007664")) { error in
                XCTAssertEqual(error as? AppProductCatalog.CatalogError, .invalidResponse)
            }
        }
        XCTAssertThrowsError(try AppProductCatalog.parse(payload(), appID: "999"))
        XCTAssertThrowsError(try AppProductCatalog.parse(Data(repeating: 32, count: 5 * 1024 * 1024 + 1), appID: "544007664"))
    }

    func testCopyAllIsOnlyCurrentIDsOnePerLine() {
        XCTAssertEqual(AppProductCatalog.copiedIDs([]), "")
        let products: [AppProductCatalog.Product] = [.init(id: "one", name: "Name", price: "$2"), .init(id: "two", name: nil, price: nil)]
        XCTAssertEqual(AppProductCatalog.copiedIDs(products), "one\ntwo")
    }

    func testFetchSuccessUsesReferer() async throws {
        let data = try payload([item("com.example.monthly")])
        ProductCatalogProtocol.set { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://apps.apple.com/us/app/id544007664")
            return (200, data)
        }
        let session = makeSession()
        defer { session.invalidateAndCancel(); ProductCatalogProtocol.set(nil) }
        let products = try await AppProductCatalog.fetch(appID: "544007664", country: "US", platform: .iOS, session: session)
        XCTAssertEqual(products.map(\.id), ["com.example.monthly"])
    }

    func testHTTPErrorsNeverExposeResponseBody() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel(); ProductCatalogProtocol.set(nil) }
        for (status, expected) in [(404, AppProductCatalog.CatalogError.unavailable), (429, .rateLimited), (401, .http(401)), (503, .http(503)), (200, .invalidResponse)] {
            ProductCatalogProtocol.set { _ in (status, Data("private-server-diagnostic".utf8)) }
            do {
                _ = try await AppProductCatalog.fetch(appID: "544007664", country: "US", platform: .iOS, session: session)
                XCTFail("Expected HTTP/parse failure")
            } catch {
                XCTAssertEqual(error as? AppProductCatalog.CatalogError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private-server-diagnostic"))
            }
        }
    }

    func testNetworkErrorsAndCancellationAreNotEmptyResults() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel(); ProductCatalogProtocol.set(nil) }
        for code in [URLError.Code.timedOut, .cancelled] {
            ProductCatalogProtocol.set { _ in throw URLError(code) }
            do {
                _ = try await AppProductCatalog.fetch(appID: "544007664", country: "US", platform: .iOS, session: session)
                XCTFail("Expected transport failure")
            } catch {
                if code == .cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual((error as? URLError)?.code, code) }
            }
        }
    }

    func testAlreadyCancelledTaskDoesNotSendRequest() async {
        ProductCatalogProtocol.set { _ in XCTFail("Cancelled task sent a request"); return (200, Data()) }
        let session = makeSession()
        defer { session.invalidateAndCancel(); ProductCatalogProtocol.set(nil) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AppProductCatalog.fetch(appID: "544007664", country: "US", platform: .iOS, session: session)
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProductCatalogProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class ProductCatalogProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (Int, Data))?
    static func set(_ value: ((URLRequest) throws -> (Int, Data))?) { lock.withLock { handler = value } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.lock.withLock { Self.handler })
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
