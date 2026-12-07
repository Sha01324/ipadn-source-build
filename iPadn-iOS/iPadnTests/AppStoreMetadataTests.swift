import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import iPadn

final class AppStoreMetadataTests: XCTestCase {
    // Reduced verbatim public fields from the real Chrome US lookup (2026-12-07).
    // Kept inline so Xcode tests do not depend on fixture resource build phases.
    private static let fixture = Data(#"""
    {"results":[{"bundleId":"com.google.chrome.ios","trackName":"Google Chrome","sellerName":"Google LLC","artistName":"Google","primaryGenreName":"Utilities","averageUserRating":4.68686,"userRatingCount":4171724,"artworkUrl512":"https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/5e/76/4e/5e764e10-747b-7e2f-009c-15d2e7d5c3f1/AppIcon-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/512x512bb.jpg","artworkUrl100":"https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/5e/76/4e/5e764e10-747b-7e2f-009c-15d2e7d5c3f1/AppIcon-0-0-1x_U007epad-0-0-0-1-0-0-sRGB-85-220.png/100x100bb.jpg","screenshotUrls":["https://is1-ssl.mzstatic.com/image/thumb/PurpleSource211/v4/85/0e/6c/850e6c73-3997-cb03-aadd-29d67f8586fa/APP_IPHONE_65-0.png/320x480bb.jpg"],"ipadScreenshotUrls":["https://is1-ssl.mzstatic.com/image/thumb/PurpleSource221/v4/95/36/7d/95367d40-0554-f2ad-1da0-e47aaa59eb69/APP_IPAD_PRO_3GEN_129-0.png/360x480bb.jpg"],"trackViewUrl":"https://apps.apple.com/us/app/google-chrome/id535886823?uo=4","trackId":535886823}]}
    """#.utf8)
    private let bundleID = "com.google.chrome.ios"

    private func response(_ url: String = "https://itunes.apple.com/lookup", status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testRealLookupFields() throws {
        let value = try XCTUnwrap(AppStoreMetadata.parse(Self.fixture, response: response(), bundleID: bundleID))
        XCTAssertEqual(value.trackName, "Google Chrome")
        XCTAssertEqual(value.sellerName, "Google LLC")
        XCTAssertEqual(value.artistName, "Google")
        XCTAssertEqual(value.developerName, "Google LLC")
        XCTAssertEqual(value.primaryGenreName, "Utilities")
        XCTAssertEqual(try XCTUnwrap(value.averageUserRating), 4.68686, accuracy: 0.000001)
        XCTAssertEqual(value.userRatingCount, 4_171_724)
        XCTAssertEqual(value.artworkURL, value.artworkUrl512)
        XCTAssertTrue(value.artworkUrl512!.absoluteString.hasSuffix("/512x512bb.jpg"))
        XCTAssertTrue(value.artworkUrl100!.absoluteString.hasSuffix("/100x100bb.jpg"))
        XCTAssertEqual(value.screenshotUrls.count, 1)
        XCTAssertEqual(value.ipadScreenshotUrls.count, 1)
        XCTAssertTrue(value.screenshotUrls[0].absoluteString.contains("APP_IPHONE_65-0.png"))
        XCTAssertTrue(value.ipadScreenshotUrls[0].absoluteString.contains("APP_IPAD_PRO_3GEN_129-0.png"))
        XCTAssertEqual(value.trackId, 535_886_823)
        XCTAssertEqual(value.trackViewUrl?.host, "apps.apple.com")
    }

    func testUntrustedOriginBodyAndURLsAreRejected() throws {
        for origin in ["http://itunes.apple.com/lookup", "https://evil.test/lookup",
                       "https://itunes.apple.com.evil.test/lookup", "https://sub.itunes.apple.com/lookup",
                       "https://user:password@itunes.apple.com/lookup", "https://itunes.apple.com:444/lookup"] {
            XCTAssertNil(AppStoreMetadata.parse(Self.fixture, response: response(origin), bundleID: bundleID), origin)
        }
        XCTAssertNil(AppStoreMetadata.parse(Self.fixture, response: response(status: 500), bundleID: bundleID))
        XCTAssertNil(AppStoreMetadata.parse(Self.fixture, response: response(), bundleID: "other.bundle"))
        XCTAssertNil(AppStoreMetadata.parse(Data(repeating: 32, count: AppStoreMetadata.bodyLimit + 1), response: response(), bundleID: bundleID))
        for url in ["http://is1.mzstatic.com/a.png", "https://mzstatic.com/a", "https://evilapple.com/a",
                    "https://is1.mzstatic.com.evil.test/a", "https://apple.com.evil.test/a", "file:///tmp/a",
                    "https://user:password@is1.mzstatic.com/a", "https://is1.mzstatic.com:444/a"] {
            XCTAssertNil(AppStoreMetadata.imageURL(url), url)
        }
        XCTAssertNotNil(AppStoreMetadata.imageURL("https://is1-ssl.mzstatic.com/a"))
        XCTAssertNotNil(AppStoreMetadata.imageURL("https://images.apple.com/a"))
        let hostile = Data(#"{"results":[{"bundleId":"com.google.chrome.ios","artistName":"Fallback","averageUserRating":99,"userRatingCount":-1,"artworkUrl512":"https://evil.test/icon","artworkUrl100":"https://is1.mzstatic.com/icon","screenshotUrls":["https://evil.test/a","https://is1.mzstatic.com/a"],"ipadScreenshotUrls":["javascript:alert(1)"],"trackViewUrl":"https://apps.apple.com.evil.test/app"}]}"#.utf8)
        let value = try XCTUnwrap(AppStoreMetadata.parse(hostile, response: response(), bundleID: bundleID))
        XCTAssertNil(value.averageUserRating)
        XCTAssertNil(value.userRatingCount)
        XCTAssertNil(value.artworkUrl512)
        XCTAssertEqual(value.artworkURL?.host, "is1.mzstatic.com")
        XCTAssertEqual(value.screenshotUrls.count, 1)
        XCTAssertTrue(value.ipadScreenshotUrls.isEmpty)
        XCTAssertNil(value.trackViewUrl)
        XCTAssertEqual(value.developerName, "Fallback")
    }

    func testLookupQueryEscapingAndCountryFallback() throws {
        let url = try XCTUnwrap(AppStoreMetadata.lookupURL(bundleID: "a&country=evil", country: "CN"))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first?.value, "a&country=evil")
        XCTAssertEqual(query.last?.value, "cn")
        XCTAssertEqual(AppStoreMetadata.countryCode(""), "us")
        XCTAssertEqual(AppStoreMetadata.countryCode("../../"), "us")
        XCTAssertNil(AppStoreMetadata.lookupURL(bundleID: "  ", country: "us"))
    }

    func testCacheTTLAndCountryIsolation() async {
        let clock = MetadataTestClock()
        let counter = MetadataFetchGate(open: true)
        let service = AppStoreMetadataService(now: { clock.date }, fetch: { url in
            await counter.fetch(url, data: Self.fixture)
        })
        let first = await service.lookup(bundleID: bundleID, country: "us")
        let repeated = await service.lookup(bundleID: bundleID, country: "US")
        XCTAssertEqual(first, repeated)
        var stats = await counter.stats
        XCTAssertEqual(stats.started, 1)
        clock.advance(299)
        _ = await service.lookup(bundleID: bundleID, country: "us")
        stats = await counter.stats
        XCTAssertEqual(stats.started, 1)
        clock.advance(1)
        _ = await service.lookup(bundleID: bundleID, country: "us")
        _ = await service.lookup(bundleID: bundleID, country: "cn")
        stats = await counter.stats
        XCTAssertEqual(stats.started, 3)
    }

    func testDuplicateRowsShareOneLookupAndOneCancellationDoesNotAbortOthers() async {
        let gate = MetadataFetchGate()
        let service = AppStoreMetadataService(fetch: { await gate.fetch($0, data: Self.fixture) })
        let cancelled = Task { await service.lookup(bundleID: bundleID, country: "us") }
        await gate.waitForStarts(1)
        let remaining = Task { await service.lookup(bundleID: bundleID, country: "us") }
        for _ in 0..<100 { await Task.yield() }
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        XCTAssertNil(cancelledResult)
        var stats = await gate.stats
        XCTAssertEqual(stats.started, 1)
        await gate.release()
        let result = await remaining.value
        XCTAssertNotNil(result)
        _ = await service.lookup(bundleID: bundleID, country: "us")
        stats = await gate.stats
        XCTAssertEqual(stats.started, 1)
    }

    func testAtMostThreeConcurrentFixtureFetches() async {
        let gate = MetadataFetchGate()
        let service = AppStoreMetadataService(fetch: { await gate.fetch($0, data: Self.fixture) })
        let countries = ["us", "cn", "gb", "de", "fr", "jp", "kr", "ca", "au", "nz", "hk", "tw"]
        let work = Task {
            await withTaskGroup(of: AppStoreMetadata?.self, returning: Int.self) { group in
                for country in countries {
                    group.addTask { await service.lookup(bundleID: "com.google.chrome.ios", country: country) }
                }
                var valid = 0
                for await value in group { if value != nil { valid += 1 } }
                return valid
            }
        }
        await gate.waitForStarts(3)
        for _ in 0..<100 { await Task.yield() }
        var stats = await gate.stats
        XCTAssertEqual(stats.started, 3)
        XCTAssertEqual(stats.peak, 3)
        await gate.release()
        let valid = await work.value
        stats = await gate.stats
        XCTAssertEqual(valid, countries.count)
        XCTAssertEqual(stats.started, countries.count)
        XCTAssertEqual(stats.peak, 3)
    }

    func testLastConsumerCancellationCancelsFetchAndDoesNotCache() async {
        let probe = MetadataCancellationProbe()
        let service = AppStoreMetadataService(fetch: { url in
            try await probe.fetch(url, data: Self.fixture)
        })
        let first = Task { await service.lookup(bundleID: bundleID, country: "us") }
        await probe.waitForStarts(1)
        first.cancel()
        let firstResult = await first.value
        XCTAssertNil(firstResult)
        await probe.waitForCancellations(1)
        let second = Task { await service.lookup(bundleID: bundleID, country: "us") }
        await probe.waitForStarts(2)
        second.cancel()
        let secondResult = await second.value
        XCTAssertNil(secondResult)
        await probe.waitForCancellations(2)
        let cancelled = await probe.cancelled
        XCTAssertEqual(cancelled, 2)
    }

    func testQueuedCancellationAndSilentNegativeCache() async {
        let gate = MetadataFetchGate()
        let service = AppStoreMetadataService(fetch: { await gate.fetch($0, data: Self.fixture) })
        let active = ["us", "cn", "gb"].map { country in
            Task { await service.lookup(bundleID: bundleID, country: country) }
        }
        await gate.waitForStarts(3)
        let queued = Task { await service.lookup(bundleID: bundleID, country: "de") }
        for _ in 0..<100 { await Task.yield() }
        queued.cancel()
        let cancelled = await queued.value
        XCTAssertNil(cancelled)
        await gate.release()
        for task in active { _ = await task.value }
        let stats = await gate.stats
        XCTAssertEqual(stats.started, 3)

        let failures = MetadataFetchGate(open: true)
        let negative = AppStoreMetadataService(fetch: { await failures.fetch($0, data: Data("not JSON".utf8)) })
        let first = await negative.lookup(bundleID: bundleID, country: "us")
        let second = await negative.lookup(bundleID: bundleID, country: "us")
        XCTAssertNil(first)
        XCTAssertNil(second)
        let failedStats = await failures.stats
        XCTAssertEqual(failedStats.started, 1)
    }
}

private final class MetadataTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1000)
    var date: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
}

private actor MetadataFetchGate {
    private var open: Bool
    private var started = 0
    private var active = 0
    private var peak = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    init(open: Bool = false) { self.open = open }
    var stats: (started: Int, peak: Int) { (started, peak) }

    func waitForStarts(_ count: Int) async {
        if started >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }

    func release() {
        open = true
        let waiting = self.waiting
        self.waiting = []
        for continuation in waiting { continuation.resume() }
    }

    func fetch(_ url: URL, data: Data) async -> (Data, HTTPURLResponse) {
        started += 1
        active += 1
        peak = max(peak, active)
        let ready = observers.filter { $0.0 <= started }
        observers.removeAll { $0.0 <= started }
        for (_, continuation) in ready { continuation.resume() }
        if !open { await withCheckedContinuation { waiting.append($0) } }
        active -= 1
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private actor MetadataCancellationProbe {
    private var started = 0
    private(set) var cancelled = 0
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func waitForStarts(_ count: Int) async {
        if started >= count { return }
        await withCheckedContinuation { startWaiters.append((count, $0)) }
    }

    func waitForCancellations(_ count: Int) async {
        if cancelled >= count { return }
        await withCheckedContinuation { cancelWaiters.append((count, $0)) }
    }

    func fetch(_ url: URL, data: Data) async throws -> (Data, HTTPURLResponse) {
        started += 1
        let ready = startWaiters.filter { $0.0 <= started }
        startWaiters.removeAll { $0.0 <= started }
        for (_, continuation) in ready { continuation.resume() }
        do {
            try await Task.sleep(nanoseconds: 10_000_000_000)
        } catch {
            cancelled += 1
            let ready = cancelWaiters.filter { $0.0 <= cancelled }
            cancelWaiters.removeAll { $0.0 <= cancelled }
            for (_, continuation) in ready { continuation.resume() }
            throw error
        }
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
