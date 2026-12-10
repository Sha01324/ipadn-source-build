import Foundation
import XCTest
@testable import iPadn

private actor LedgerProbe {
    var calls: [(Int, Int)] = []
    var active = 0
    var peak = 0
    var returned: [String: Int] = [:]
    func begin(_ year: Int, _ page: Int) { calls.append((year, page)); active += 1; peak = max(peak, active) }
    func end(_ year: Int, _ page: Int, success: Bool) {
        active -= 1
        if success { returned["\(year):\(page)", default: 0] += 1 }
    }
    func snapshot() -> ([(Int, Int)], Int, [String: Int]) { (calls, peak, returned) }
}

private func ledgerFixture(_ year: Int, _ page: Int, complete: Bool = false, lines: Int = 1) throws -> Data {
    let items: [[String: Any]] = (0..<lines).map {
        ["item-id": "line-\($0)", "item-name": "Synthetic \(year)-\(page)-\($0)", "kind": "Subscription"]
    }
    let purchases: [[String: Any]] = lines == 0 ? [] : [["order-id": "SYNTHETIC-\(year)-\(page)", "items": items]]
    return try JSONSerialization.data(withJSONObject: ["data": ["attributes": ["is-complete": complete, "purchases": purchases]]])
}

final class CommerceSyncResumeTests: XCTestCase {
    @MainActor func testSlowFrontYearsRotateAcrossTimeoutSegments() async throws {
        let years = Array((2008...2026).reversed())
        let first = try ledgerFixture(2026, 1)
        let terminal = try Dictionary(uniqueKeysWithValues: years.map { ($0, try ledgerFixture($0, 1, complete: true)) })
        for concurrency in [1, 6] {
            var policy = CommerceSyncPolicy(); policy.concurrency = concurrency; policy.timeout = 3
            let session = CommerceSync(policy: policy)
            let probe = LedgerProbe()
            let slow = Set(years.prefix(concurrency))
            var result = CommerceSyncProgress()
            for segment in 1...3 {
                result = try await session.run(years: years, accountID: "fairness-only") { year, page in
                    await probe.begin(year, page)
                    do {
                        if slow.contains(year) && !(year == 2026 && page == 1) {
                            try await Task.sleep(nanoseconds: 100_000_000_000)
                        }
                        let data = year == 2026 ? first : terminal[year]!
                        await probe.end(year, page, success: true)
                        return data
                    } catch {
                        await probe.end(year, page, success: false)
                        throw error
                    }
                }
                XCTAssertFalse(result.complete)
                XCTAssertTrue(result.issues.contains { $0.reason == .timeout })
                let (calls, peak, _) = await probe.snapshot()
                XCTAssertTrue(peak <= concurrency)
                if segment == 1 {
                    XCTAssertEqual(result.pages, 1)
                    XCTAssertTrue(calls.allSatisfy { slow.contains($0.0) })
                } else {
                    XCTAssertTrue(calls.contains { !slow.contains($0.0) }, "resume must offer unattempted old years a worker")
                }
                XCTAssertTrue(calls.filter { slow.contains($0.0) && !($0.0 == 2026 && $0.1 == 1) }.allSatisfy {
                    $0.1 == ($0.0 == 2026 ? 2 : 1)
                }, "dispatch must never advance an unconfirmed slow page cursor")
                print("PASS cross-segment fairness concurrency=\(concurrency) segment=\(segment): pages=\(result.pages) completedYears=\(result.completedYears)")
            }
            XCTAssertEqual(result.completedYears, years.count - concurrency)
            XCTAssertEqual(result.pages, 1 + years.count - concurrency)
            XCTAssertEqual(result.lineCount, result.pages)
            let (calls, _, returned) = await probe.snapshot()
            XCTAssertEqual(calls.filter { $0.0 == 2026 && $0.1 == 1 }.count, 3)
            for year in years where !slow.contains(year) { XCTAssertEqual(returned["\(year):1"], 1) }
            session.invalidate()
            XCTAssertTrue(session.progress.pages == 0 && !session.canContinue)
        }
        print("PASS slow front pages cannot starve fast old years across timeout segments; handshake not recounted and slow cursors unchanged")
    }
    @MainActor func testOnlyFirstPageSerialThenBoundedFairPages() async throws {
        for concurrency in [1, 3] {
            var policy = CommerceSyncPolicy(); policy.concurrency = concurrency
            let probe = LedgerProbe()
            let result = try await CommerceSync(policy: policy).run(years: [2026, 2025, 2024, 2023]) { year, page in
                await probe.begin(year, page)
                try await Task.sleep(nanoseconds: 1_000_000)
                await probe.end(year, page, success: true)
                return try ledgerFixture(year, page, complete: year != 2026 || page == 20)
            }
            let (calls, peak, _) = await probe.snapshot()
            XCTAssertTrue(result.complete && result.completedYears == 4 && result.pages == 23)
            XCTAssertEqual(calls.first?.0, 2026); XCTAssertEqual(calls.first?.1, 1)
            XCTAssertTrue(calls.firstIndex { $0.0 == 2025 }! < calls.firstIndex { $0.0 == 2026 && $0.1 == 20 }!)
            XCTAssertTrue(peak <= concurrency && (concurrency == 1 || peak > 1))
            for year in [2026, 2025, 2024, 2023] {
                XCTAssertEqual(calls.filter { $0.0 == year }.map { $0.1 }, year == 2026 ? Array(1...20) : [1])
            }
        }
        print("PASS fairness: only first page serial, bounded parallelism, per-year order, concurrency=1/3")
    }

    @MainActor func test2000LinesAcrossTimeoutSegmentsExactlyOnce() async throws {
        var policy = CommerceSyncPolicy(); policy.timeout = 10
        let session = CommerceSync(policy: policy)
        let years = Array((2008...2026).reversed())
        let probe = LedgerProbe()
        var final = CommerceSyncProgress()
        var segments = 0
        for segment in 1...30 {
            segments = segment
            let before = final.lineCount
            let lastAllowed = segment * 25
            final = try await session.run(years: years, accountID: "synthetic-account") { year, page in
                await probe.begin(year, page)
                do {
                    if year == 2026 && page > lastAllowed { try await Task.sleep(nanoseconds: 100_000_000_000) }
                    let data = try ledgerFixture(year, page, complete: year != 2026 || page == 125, lines: year == 2026 ? 16 : 0)
                    await probe.end(year, page, success: true)
                    return data
                } catch {
                    await probe.end(year, page, success: false)
                    throw error
                }
            }
            XCTAssertTrue(final.lineCount >= before && final.lineCount <= min(segment * 400, 2000))
            XCTAssertTrue(final.completedYears <= 19)
            if !final.complete { XCTAssertTrue(final.issues.contains { $0.reason == .timeout }) }
            print("PASS timeout segment \(segment): lines=\(final.lineCount) years=\(final.completedYears)/19 pages=\(final.pages)")
            if final.complete { break }
        }
        XCTAssertTrue(final.complete && final.completedYears == 19 && segments >= 5)
        XCTAssertEqual(final.lineCount, 2000)
        XCTAssertEqual(final.pages, 143)
        XCTAssertEqual(Set(final.invoices.flatMap(\.lines).map(\.id)).count, 2000)
        let (calls, peak, returned) = await probe.snapshot()
        XCTAssertTrue(peak <= 6)
        XCTAssertEqual(returned["2026:1"], segments) // non-ingesting resume handshake checks
        for page in 2...125 { XCTAssertTrue((returned["2026:\(page)"] ?? 0) >= 1) }
        // A response that races cancellation before parse/commit is intentionally fetched again.
        for year in 2008...2025 { XCTAssertEqual(calls.filter { $0.0 == year }.count, 1) }
        let after = try await session.run(years: years, accountID: "synthetic-account") { _, _ in
            preconditionFailure("completed checkpoint must not fetch or recount")
        }
        XCTAssertEqual(after.pages, 143); XCTAssertEqual(after.completedYears, 19)
        print("PASS stable offset fixture: exactly 2000 unique lines, \(segments) segments, completed years never recounted")
    }

    @MainActor func testFailureRetriesUncommittedPageAndResumeHandshake() async throws {
        let session = CommerceSync()
        let first = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            if year == 2026 && page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, page, complete: year == 2025)
        }
        XCTAssertEqual(first.pages, 2); XCTAssertEqual(first.completedYears, 1)
        let denied = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            XCTAssertTrue(year == 2026 && page == 1, "resume must validate handshake before fanout")
            throw HTTPStatusError(code: 403)
        }
        XCTAssertFalse(denied.complete); XCTAssertEqual(denied.pages, 2)
        XCTAssertEqual(denied.issues.first?.reason, .http(403))
        let probe = LedgerProbe()
        let done = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, page, complete: page == 2)
        }
        let (calls, _, _) = await probe.snapshot()
        XCTAssertEqual(calls.map { $0.1 }, [1, 2]); XCTAssertTrue(calls.allSatisfy { $0.0 == 2026 })
        XCTAssertTrue(done.complete && done.pages == 3 && done.completedYears == 2 && done.lineCount == 3)
        print("PASS failed page is retried, resume 403 is not success, confirmed/completed work retained")
    }

    @MainActor func testCancellationRetainsCheckpointAndRetriesPage() async throws {
        let session = CommerceSync()
        let task = Task { @MainActor in
            try await session.run(years: [2026], accountID: "A") { year, page in
                if page == 2 { try await Task.sleep(nanoseconds: 10_000_000_000) }
                return try ledgerFixture(year, page)
            }
        }
        while session.progress.pages == 0 { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("cancellation swallowed") } catch is CancellationError {}
        XCTAssertTrue(session.canContinue && session.progress.pages == 1)
        let done = try await session.run(years: [2026], accountID: "A") { year, page in
            return try ledgerFixture(year, page, complete: page == 2)
        }
        XCTAssertTrue(done.complete && done.pages == 2 && done.lineCount == 2)
        print("PASS cancellation retains confirmed page and resume retries the uncommitted page")
    }

    @MainActor func testParseFailureCannotAdvanceCursor() async throws {
        let session = CommerceSync()
        let partial = try await session.run(years: [2026]) { year, page in
            if page == 2 {
                return Data(#"{"data":{"attributes":{"is-complete":false,"purchases":[{"order-id":"BAD","items":{}}]}}}"#.utf8)
            }
            return try ledgerFixture(year, page)
        }
        XCTAssertTrue(partial.pages == 1 && partial.issues.first?.page == 2)
        let done = try await session.run(years: [2026]) { year, page in
            XCTAssertTrue(page <= 2)
            return try ledgerFixture(year, page, complete: page == 2)
        }
        XCTAssertTrue(done.complete && done.pages == 2 && done.lineCount == 2)
        print("PASS parser failure commits neither cursor nor pages; retry reads the same page")
    }

    @MainActor func testFirstBatchCycleStrictCompletionAndLimits() async throws {
        let loop = try await CommerceSync().run(years: [2026]) { year, page in
            try ledgerFixture(year, page % 2 == 1 ? 1 : 2)
        }
        XCTAssertTrue(loop.pages == 2 && loop.issues.first?.reason == .repeatedPage)
        let terminal = try await CommerceSync().run(years: [2026]) { year, page in
            try ledgerFixture(year, 1, complete: page == 2)
        }
        XCTAssertTrue(terminal.complete && terminal.pages == 2 && terminal.lineCount == 1)
        for flag in ["null", "0", "1", "\"true\"", "\"false\""] {
            let data = Data("{\"data\":{\"attributes\":{\"is-complete\":\(flag),\"purchases\":[]}}}".utf8)
            let invalid = try await CommerceSync().run(years: [2026]) { _, _ in data }
            XCTAssertTrue(invalid.pages == 0 && !invalid.complete && invalid.issues.first?.reason == .responseUnrecognized)
        }
        var policy = CommerceSyncPolicy(); policy.maxPageBytes = 16
        let oversized = try await CommerceSync(policy: policy).run(years: [2026]) { year, page in try ledgerFixture(year, page) }
        XCTAssertTrue(oversized.pages == 0 && oversized.issues.first?.reason == .responseTooLarge)
        policy = CommerceSyncPolicy(); policy.maxPagesPerYear = 2
        let session = CommerceSync(policy: policy)
        let capped = try await session.run(years: [2026]) { year, page in try ledgerFixture(year, page) }
        XCTAssertTrue(capped.pages == 2 && capped.issues.first?.reason == .pageLimit)
        let retry = try await session.run(years: [2026]) { year, page in
            XCTAssertEqual(page, 1) // only handshake; page 3 is rejected before fetching
            return try ledgerFixture(year, page)
        }
        XCTAssertTrue(retry.pages == 2 && retry.issues.first?.reason == .pageLimit)
        print("PASS repeat detection includes first batch, terminal bool authoritative, strict bool and persistent page/byte limits")
    }

    @MainActor func testChangedOffsetHeadRequiresExplicitRestart() async throws {
        let session = CommerceSync()
        _ = try await session.run(years: [2026]) { year, page in
            if page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, page)
        }
        let changed = try await session.run(years: [2026]) { year, page in
            XCTAssertEqual(page, 1)
            return try ledgerFixture(year, 999)
        }
        XCTAssertTrue(changed.pages == 1 && changed.lineCount == 1 && !changed.complete)
        XCTAssertEqual(changed.issues.first?.reason, .historyChanged)
        let refreshed = try await CommerceSync().run(years: [2026]) { year, _ in
            try ledgerFixture(year, 999, complete: true)
        }
        XCTAssertTrue(refreshed.complete && refreshed.lineCount == 1)
        XCTAssertTrue(refreshed.invoices[0].id.contains("999"))
        print("PASS changed offset head blocks continuation; explicit new sync refreshes newest data")
    }

    @MainActor func testAccountScopeAndLifecycleClearContract() async throws {
        let session = CommerceSync()
        _ = try await session.run(years: [2026], accountID: "account-A-generation-1") { year, page in
            if page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, page)
        }
        for identity in ["account-B-generation-2", "account-A-generation-3"] {
            do {
                _ = try await session.run(years: [2026], accountID: identity) { _, _ in preconditionFailure("cross-account fetch") }
                preconditionFailure("cross-account checkpoint accepted")
            } catch let stop as CommerceSyncStop { XCTAssertEqual(stop, .checkpointMismatch) }
        }
        session.ledgerCookie = "synthetic=not-a-credential"; session.ledgerPod = "01"
        session.invalidate()
        XCTAssertTrue(session.progress.pages == 0 && session.progress.invoices.isEmpty && !session.canContinue)
        XCTAssertNil(session.ledgerCookie); XCTAssertNil(session.ledgerPod)
        do {
            _ = try await session.run(years: [2026]) { _, _ in preconditionFailure("invalidated checkpoint fetch") }
            preconditionFailure("invalidated checkpoint accepted")
        } catch is CancellationError {}
        let inFlight = CommerceSync()
        let task = Task { @MainActor in
            try await inFlight.run(years: [2026]) { year, page in
                try await Task.sleep(nanoseconds: 50_000_000)
                return try ledgerFixture(year, page, complete: true)
            }
        }
        while inFlight.progress.totalYears == 0 { await Task.yield() }
        inFlight.invalidate()
        do { _ = try await task.value; preconditionFailure("late response revived cleared state") } catch is CancellationError {}
        XCTAssertTrue(inFlight.progress.pages == 0 && inFlight.progress.invoices.isEmpty)
        print("PASS account/generation mismatch rejects reuse; lifecycle clear erases rows/cookies/cursors and rejects late commits")
    }
}
