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

    @MainActor func testChangedOffsetHeadReplaysOnlyLatestYear() async throws {
        let session = CommerceSync()
        let initial = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            if year == 2026 && page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, page, complete: year == 2025)
        }
        XCTAssertEqual(initial.pages, 2)
        XCTAssertEqual(initial.completedYears, 1)
        let changed = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            XCTAssertEqual(year, 2026)
            if page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, 999)
        }
        XCTAssertFalse(changed.complete)
        XCTAssertEqual(changed.completedYears, 1)
        XCTAssertEqual(changed.invoices, initial.invoices)
        XCTAssertEqual(changed.issues.first?.reason, .http(503))
        let probe = LedgerProbe()
        let refreshed = try await session.run(years: [2026, 2025], accountID: "A") { year, page in
            await probe.begin(year, page)
            await probe.end(year, page, success: true)
            return try ledgerFixture(year, page == 1 ? 999 : 1000, complete: page == 2)
        }
        let (calls, _, _) = await probe.snapshot()
        XCTAssertTrue(calls.allSatisfy { $0.0 == 2026 })
        XCTAssertEqual(calls.map { $0.1 }, [1, 2, 1])
        XCTAssertTrue(refreshed.complete)
        XCTAssertEqual(refreshed.pages, 3)
        XCTAssertEqual(refreshed.lineCount, 3)
        XCTAssertTrue(refreshed.invoices.contains { $0.id == "SYNTHETIC-2025-1" })
        XCTAssertFalse(refreshed.invoices.contains { $0.id == "SYNTHETIC-2026-1" })
        XCTAssertTrue(refreshed.invoices.contains { $0.id == "SYNTHETIC-2026-999" })
        print("PASS changed head replays only latest year; old rows survive failure until verified replacement; completed history untouched")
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

extension CommerceSyncResumeTests {
    @MainActor private func rolloverDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rollover244-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor func testRolloverCompletedHistoryAndNewYearRefresh() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try CommerceSync.restoring(accountID: "rollover-complete", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await first.run(years: [2026, 2025], accountID: "rollover-complete") { year, page in
            try ledgerFixture(year, page, complete: true)
        }
        let restored = try CommerceSync.restoring(accountID: "rollover-complete", policy: CommerceSyncPolicy(), directory: directory)
        let probe = LedgerProbe()
        let expanded = try await restored.run(years: [2027, 2026, 2025], accountID: "rollover-complete") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, page, complete: true)
        }
        XCTAssertTrue(expanded.complete)
        XCTAssertEqual(expanded.totalYears, 3); XCTAssertEqual(expanded.completedYears, 3)
        XCTAssertEqual(expanded.pages, 3); XCTAssertEqual(expanded.lineCount, 3)
        var calls = await probe.snapshot()
        XCTAssertEqual(calls.0.map { $0.0 }, [2027])
        let again = try CommerceSync.restoring(accountID: "rollover-complete", policy: CommerceSyncPolicy(), directory: directory)
        XCTAssertEqual(again.progress.totalYears, 3)
        _ = try await again.run(years: [2027, 2026, 2025], accountID: "rollover-complete") { _, _ in
            preconditionFailure("complete expanded scope refetched")
        }
        try again.refreshLatest()
        XCTAssertEqual(again.progress.lineCount, 3)
        let refreshed = try await again.run(years: [2027, 2026, 2025], accountID: "rollover-complete") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, 99, complete: true)
        }
        calls = await probe.snapshot()
        XCTAssertTrue(calls.0.allSatisfy { $0.0 == 2027 && $0.1 == 1 })
        XCTAssertEqual(calls.0.count, 3) // new year + replacement head + final verification
        XCTAssertTrue(refreshed.complete); XCTAssertEqual(refreshed.pages, 3); XCTAssertEqual(refreshed.lineCount, 3)
        XCTAssertTrue(refreshed.invoices.contains { $0.id == "SYNTHETIC-2026-1" })
        XCTAssertTrue(refreshed.invoices.contains { $0.id == "SYNTHETIC-2025-1" })
        XCTAssertTrue(refreshed.invoices.contains { $0.id == "SYNTHETIC-2027-99" })
        print("PASS rollover completed historical years not refetched; expanded range persists; refresh targets new maximum only")
    }
}

extension CommerceSyncResumeTests {
    @MainActor func testRolloverPreservesUnfinishedCursorAcrossRestore() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try CommerceSync.restoring(accountID: "rollover-cursor", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await old.run(years: [2026, 2025], accountID: "rollover-cursor") { year, page in
            if year == 2026 && page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, page, complete: year == 2025)
        }
        let expanded = try CommerceSync.restoring(accountID: "rollover-cursor", policy: CommerceSyncPolicy(), directory: directory)
        let partial = try await expanded.run(years: [2027, 2026, 2025], accountID: "rollover-cursor") { _, _ in
            throw HTTPStatusError(code: 503)
        }
        XCTAssertEqual(partial.totalYears, 3); XCTAssertEqual(partial.pages, 2); XCTAssertEqual(partial.lineCount, 2)
        let again = try CommerceSync.restoring(accountID: "rollover-cursor", policy: CommerceSyncPolicy(), directory: directory)
        XCTAssertEqual(again.progress.totalYears, 3); XCTAssertEqual(again.progress.pages, 2)
        let probe = LedgerProbe()
        let done = try await again.run(years: [2027, 2026, 2025], accountID: "rollover-cursor") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, page, complete: true)
        }
        let calls = await probe.snapshot()
        XCTAssertEqual(calls.0.map { "\($0.0):\($0.1)" }.sorted(), ["2026:2", "2027:1"])
        XCTAssertTrue(done.complete); XCTAssertEqual(done.pages, 4); XCTAssertEqual(done.lineCount, 4)
        print("PASS rollover unconfirmed old cursor remains page2; new range survives failed first request and disk restore")
    }

    @MainActor func testRolloverRetainsRefreshStagingAndVerifiesOldYear() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try CommerceSync.restoring(accountID: "rollover-stage", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await old.run(years: [2026, 2025], accountID: "rollover-stage") { year, page in
            try ledgerFixture(year, page, complete: true)
        }
        try old.refreshLatest()
        _ = try await old.run(years: [2026, 2025], accountID: "rollover-stage") { year, page in
            if page == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, 99)
        }
        let restored = try CommerceSync.restoring(accountID: "rollover-stage", policy: CommerceSyncPolicy(), directory: directory)
        XCTAssertTrue(restored.progress.refreshingLatest); XCTAssertEqual(restored.progress.lineCount, 2)
        let probe = LedgerProbe()
        let done = try await restored.run(years: [2027, 2026, 2025], accountID: "rollover-stage") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, year == 2026 ? (page == 1 ? 99 : 100) : page, complete: year != 2026 || page == 2)
        }
        let calls = await probe.snapshot()
        XCTAssertEqual(calls.0.map { "\($0.0):\($0.1)" }.sorted(), ["2026:1", "2026:2", "2027:1"])
        XCTAssertTrue(done.complete); XCTAssertFalse(done.refreshingLatest)
        XCTAssertEqual(done.pages, 4); XCTAssertEqual(done.lineCount, 4)
        XCTAssertTrue(done.invoices.contains { $0.id == "SYNTHETIC-2026-99" })
        XCTAssertTrue(done.invoices.contains { $0.id == "SYNTHETIC-2026-100" })
        XCTAssertFalse(done.invoices.contains { $0.id == "SYNTHETIC-2026-1" })
        print("PASS rollover keeps old refresh staging cursor and retained rows until old-year head verification")
    }
}

extension CommerceSyncResumeTests {
    @MainActor func testRolloverRejectsAccountRemovalReorderAndGaps() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sync = try CommerceSync.restoring(accountID: "rollover-scope", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await sync.run(years: [2026, 2025], accountID: "rollover-scope") { year, page in
            try ledgerFixture(year, page, complete: true)
        }
        let file = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)[0]
        let original = try Data(contentsOf: file)
        for (account, years) in [("other", [2027, 2026, 2025]), ("rollover-scope", [2026]),
                                 ("rollover-scope", [2025, 2026]), ("rollover-scope", [2027, 2025, 2026]),
                                 ("rollover-scope", [2028, 2026, 2025]), ("rollover-scope", [2027, 2028, 2026, 2025]),
                                 ("rollover-scope", [2027, 2027, 2026, 2025]), ("rollover-scope", [2026, 2025, 2024]),
                                 ("rollover-scope", [])] {
            do {
                _ = try await sync.run(years: years, accountID: account) { _, _ in preconditionFailure("invalid range fetched") }
                preconditionFailure("invalid scope accepted")
            } catch let stop as CommerceSyncStop { XCTAssertEqual(stop, .checkpointMismatch) }
            XCTAssertEqual(sync.progress.totalYears, 2); XCTAssertEqual(sync.progress.pages, 2)
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        let skippedCalendarYears = try await sync.run(years: [2028, 2027, 2026, 2025], accountID: "rollover-scope") { year, page in
            XCTAssertTrue(year > 2026)
            return try ledgerFixture(year, page, complete: true)
        }
        XCTAssertTrue(skippedCalendarYears.complete); XCTAssertEqual(skippedCalendarYears.lineCount, 4)
        print("PASS rollover rejects account changes, deletion, reordering, duplicated/gapped additions; accepts contiguous multi-year prefix")
    }

    @MainActor func testRolloverFailedExtensionDoesNotMoveScopeOrDisk() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sync = try CommerceSync.restoring(accountID: "rollover-disk", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await sync.run(years: [2026], accountID: "rollover-disk") { year, page in try ledgerFixture(year, page, complete: true) }
        let file = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)[0]
        let bytes = try Data(contentsOf: file)
        let backup = directory.appendingPathComponent("original-checkpoint")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            _ = try await sync.run(years: [2027, 2026], accountID: "rollover-disk") { _, _ in preconditionFailure("failed extension fetched") }
            preconditionFailure("extension storage failure swallowed")
        } catch let stop as CommerceSyncStop { XCTAssertEqual(stop, .persistenceFailed) }
        XCTAssertEqual(sync.progress.totalYears, 1); XCTAssertEqual(sync.progress.pages, 1)
        XCTAssertEqual(try Data(contentsOf: backup), bytes)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        _ = try await sync.run(years: [2026], accountID: "rollover-disk") { _, _ in preconditionFailure("failed extension moved memory scope") }
        let restored = try CommerceSync.restoring(accountID: "rollover-disk", policy: CommerceSyncPolicy(), directory: directory)
        XCTAssertEqual(restored.progress.totalYears, 1)
        let done = try await restored.run(years: [2027, 2026], accountID: "rollover-disk") { year, page in
            XCTAssertEqual(year, 2027); return try ledgerFixture(year, page, complete: true)
        }
        XCTAssertTrue(done.complete); XCTAssertEqual(done.totalYears, 2); XCTAssertEqual(done.lineCount, 2)
        print("PASS failed rollover persistence advances neither scope nor cursor; original bytes retained; disk restoration retries expansion")
    }
}

extension CommerceSyncResumeTests {
    @MainActor func testRolloverChangedOldStagingRestartsOnlyThatYear() async throws {
        let directory = try rolloverDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try CommerceSync.restoring(accountID: "rollover-changed-stage", policy: CommerceSyncPolicy(), directory: directory)
        _ = try await old.run(years: [2026, 2025], accountID: "rollover-changed-stage") { year, page in
            try ledgerFixture(year, page, complete: true)
        }
        try old.refreshLatest()
        let firstProbe = LedgerProbe()
        _ = try await old.run(years: [2026, 2025], accountID: "rollover-changed-stage") { year, page in
            await firstProbe.begin(year, page); await firstProbe.end(year, page, success: true)
            if (await firstProbe.snapshot()).0.count == 2 { throw HTTPStatusError(code: 503) }
            return try ledgerFixture(year, 99, complete: true)
        }
        let restored = try CommerceSync.restoring(accountID: "rollover-changed-stage", policy: CommerceSyncPolicy(), directory: directory)
        let changed = try await restored.run(years: [2027, 2026, 2025], accountID: "rollover-changed-stage") { year, page in
            return try ledgerFixture(year, year == 2026 ? 100 : page, complete: true)
        }
        XCTAssertEqual(changed.issues.first?.reason, .historyChanged)
        XCTAssertEqual(changed.completedYears, 2) // 2027 and 2025 remain confirmed; reset only changed 2026 staging
        XCTAssertEqual(changed.pages, 2)
        XCTAssertEqual(changed.lineCount, 3)
        let again = try CommerceSync.restoring(accountID: "rollover-changed-stage", policy: CommerceSyncPolicy(), directory: directory)
        let probe = LedgerProbe()
        let done = try await again.run(years: [2027, 2026, 2025], accountID: "rollover-changed-stage") { year, page in
            await probe.begin(year, page); await probe.end(year, page, success: true)
            return try ledgerFixture(year, year == 2026 ? 100 : page, complete: true)
        }
        let calls = await probe.snapshot()
        XCTAssertEqual(calls.0.filter { $0.0 == 2027 }.count, 1) // one non-ingesting latest-head handshake, not replay+verification
        XCTAssertEqual(calls.0.filter { $0.0 == 2026 }.count, 2) // accept replacement + verify same old year
        XCTAssertFalse(calls.0.contains { $0.0 == 2025 })
        XCTAssertTrue(done.complete); XCTAssertEqual(done.pages, 3); XCTAssertEqual(done.lineCount, 3)
        XCTAssertTrue(done.invoices.contains { $0.id == "SYNTHETIC-2026-100" })
        XCTAssertFalse(done.invoices.contains { $0.id == "SYNTHETIC-2026-1" })
        print("PASS changed old-year staging resets that year only after rollover; confirmed new year preserved and disk retry completes")
    }
}
