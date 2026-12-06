import Foundation
import XCTest
@testable import TestFlightKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class TFTransferCookieTests: XCTestCase {
    func testBackgroundPolicyConfigurationAndIdentifiers() {
        let legacy = TFBackgroundSessionHub.configuration(isolatedCookies: false)
        let isolated = TFBackgroundSessionHub.configuration(isolatedCookies: true)
        XCTAssertNotEqual(TFTransfer.backgroundSessionIdentifier,
                          TFTransfer.backgroundSessionIdentifier(isolatedCookies: true))
        XCTAssertEqual(TFTransfer.backgroundSessionIdentifier(isolatedCookies: false), TFTransfer.backgroundSessionIdentifier)
        XCTAssertNil(isolated.httpCookieStorage)
        XCTAssertFalse(isolated.httpShouldSetCookies)
        XCTAssertEqual(isolated.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(legacy.httpShouldSetCookies, URLSessionConfiguration.default.httpShouldSetCookies)
        XCTAssertNotNil(legacy.httpCookieStorage)
        XCTAssertTrue(TFBackgroundSessionHub.hub(identifier: TFTransfer.backgroundSessionIdentifier) === TFBackgroundSessionHub.shared)
        XCTAssertTrue(TFBackgroundSessionHub.hub(identifier: TFTransfer.backgroundSessionIdentifier(isolatedCookies: true)) === TFBackgroundSessionHub.isolated)
        XCTAssertNil(TFBackgroundSessionHub.hub(identifier: "other.feature"))
    }

    func testResumeDataCannotCrossBackgroundPolicy() throws {
        for isolated in [false, true] {
            let data = try PropertyListSerialization.data(fromPropertyList: [
                "NSURLSessionResumeInfoBackgroundIdentifier": TFTransfer.backgroundSessionIdentifier(isolatedCookies: isolated)
            ], format: .binary, options: 0)
            XCTAssertTrue(TFTransfer.isResumeDataCompatible(data, usingBackground: true, isolatedCookies: isolated))
            XCTAssertFalse(TFTransfer.isResumeDataCompatible(data, usingBackground: true, isolatedCookies: !isolated))
            XCTAssertFalse(TFTransfer.isResumeDataCompatible(data, usingBackground: false, isolatedCookies: isolated))
        }
        XCTAssertFalse(TFTransfer.isResumeDataCompatible(nil, usingBackground: false))
        XCTAssertFalse(TFTransfer.isResumeDataCompatible(Data(), usingBackground: true))
    }

    func testReusedHandleRejectsOldAndLateResumeData() {
        let handle = TFTransferHandle()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let old = handle.beginTransfer()
        let oldTask = session.downloadTask(with: URL(string: "http://127.0.0.1:1/unused")!)
        handle.attach(oldTask, transferID: old)
        handle.storePausedResumeData(Data([1]), task: oldTask)
        let current = handle.beginTransfer()
        XCTAssertNil(handle.takePausedResumeData(transferID: current))
        handle.storePausedResumeData(Data([2]), task: oldTask)
        XCTAssertNil(handle.takePausedResumeData(transferID: current))
        let task = session.downloadTask(with: URL(string: "http://127.0.0.1:1/unused")!)
        handle.attach(task, transferID: current)
        handle.storePausedResumeData(Data([3]), task: task)
        XCTAssertNil(handle.takePausedResumeData(transferID: old))
        XCTAssertEqual(handle.takePausedResumeData(transferID: current), Data([3]))
        XCTAssertNil(handle.takePausedResumeData(transferID: current))
    }

    func testBackgroundCompletionRoutesAndChainsPerIdentifier() async {
        let legacy = expectation(description: "legacy chained callbacks")
        legacy.expectedFulfillmentCount = 2
        let isolated = expectation(description: "isolated callback")
        let counts = TFCDNCompletionCounts()
        XCTAssertFalse(TFTransfer.handleBackgroundEvents(identifier: "other.feature", completionHandler: {
            XCTFail("Unknown identifier consumed completion")
        }))
        XCTAssertTrue(TFTransfer.handleBackgroundEvents(identifier: TFTransfer.backgroundSessionIdentifier, completionHandler: { counts.increment("legacy"); legacy.fulfill() }))
        TFTransfer.handleBackgroundEvents(completionHandler: { counts.increment("legacy"); legacy.fulfill() })
        XCTAssertTrue(TFTransfer.handleBackgroundEvents(identifier: TFTransfer.backgroundSessionIdentifier(isolatedCookies: true), completionHandler: { counts.increment("isolated"); isolated.fulfill() }))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Synthetic delegate delivery proves routing, not nsurlsessiond/UIApplication lifecycle.
        TFBackgroundSessionHub.isolated.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        await fulfillment(of: [isolated], timeout: 2)
        XCTAssertEqual(counts.value("isolated"), 1)
        XCTAssertEqual(counts.value("legacy"), 0)
        TFBackgroundSessionHub.shared.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        await fulfillment(of: [legacy], timeout: 2)
        XCTAssertEqual(counts.value("legacy"), 2)
        XCTAssertEqual(counts.value("isolated"), 1)
        // A second delivery must not call already drained completions.
        TFBackgroundSessionHub.isolated.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        TFBackgroundSessionHub.shared.urlSessionDidFinishEvents(forBackgroundURLSession: session)
    }

    func testActualLoopbackDownloadTasksCookieControlsAndRetries() async throws {
        guard let value = ProcessInfo.processInfo.environment["TF_CDN_LOOPBACK_BASE_URL"],
              let components = URLComponents(string: value),
              components.scheme == "http", components.host == "127.0.0.1",
              let port = components.port, (1...65535).contains(port),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let base = components.url else {
            XCTFail("TF_CDN_LOOPBACK_BASE_URL must be an explicit http://127.0.0.1:<port> fixture; use tools/tf_cdn_loopback.py")
            return
        }
        let previousMode = TFNet.mode
        let previousForeground = TFTransfer.preferForegroundSession
        TFNet.mode = .direct
        TFTransfer.preferForegroundSession = true
        let shared = HTTPCookieStorage.shared
        let name = "tf_cdn_foreign_fixture"
        let responseName = "tf_cdn_response_fixture"
        let oldCookies = (shared.cookies ?? []).filter { $0.domain == base.host! && [name, responseName].contains($0.name) }
        func removeFixtures() {
            for cookie in shared.cookies ?? [] where cookie.domain == base.host! && [name, responseName].contains(cookie.name) { shared.deleteCookie(cookie) }
        }
        removeFixtures()
        shared.setCookie(try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "local-only", .domain: base.host!, .path: "/"])))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            TFNet.mode = previousMode
            TFTransfer.preferForegroundSession = previousForeground
            removeFixtures()
            for cookie in oldCookies { shared.setCookie(cookie) }
            try? FileManager.default.removeItem(at: output)
        }
        let handle = TFTransferHandle()
        for path in ["isolated", "retry-same", "retry-rotate"] {
            let result = try await TFTransfer.download(url: base.appendingPathComponent(path), to: output,
                handle: handle, isolatedCookies: true, progress: { _, _ in }, refresh: {
                    path == "retry-rotate" ? base.appendingPathComponent("rotated") : nil
                }, log: { _ in })
            XCTAssertGreaterThan(result.bytes, 0)
            XCTAssertFalse((shared.cookies ?? []).contains { $0.domain == base.host! && $0.name == responseName })
            let body = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as! [String: String]
            XCTAssertEqual(body["cookie"], "")
            XCTAssertEqual(result.attempts.count, path == "isolated" ? 1 : 2)
        }
        // Omit the new parameter: the old Mac/default behavior must still send and accept cookies.
        _ = try await TFTransfer.download(url: base.appendingPathComponent("legacy"), to: output,
            handle: handle, progress: { _, _ in }, refresh: { nil }, log: { _ in })
        let legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as! [String: String]
        XCTAssertTrue(legacy["cookie"]?.contains(name + "=local-only") == true)
        XCTAssertTrue((shared.cookies ?? []).contains { $0.domain == base.host! && $0.name == responseName })
        // Reuse the same handle after a cookie-bearing transfer; isolation must still hold.
        _ = try await TFTransfer.download(url: base.appendingPathComponent("isolated-after-legacy"), to: output,
            handle: handle, isolatedCookies: true, progress: { _, _ in }, refresh: { nil }, log: { _ in })
        let final = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as! [String: String]
        XCTAssertEqual(final["cookie"], "")
    }
}

private final class TFCDNCompletionCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    func increment(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key, default: 0] += 1
    }
    func value(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return values[key, default: 0]
    }
}
