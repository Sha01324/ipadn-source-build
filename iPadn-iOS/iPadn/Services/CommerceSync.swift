import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Ledger-only policy. Ordinary owned-app history keeps its existing scheduling and limits.
struct CommerceSyncPolicy: Sendable {
    var timeout: TimeInterval = 120
    var maxPagesPerYear = 1000
    var concurrency = 6
    var maxPageBytes = 8 * 1024 * 1024
}

enum CommerceSyncStop: Error, Equatable, Sendable {
    case timeout, pageLimit, repeatedPage, responseUnrecognized, responseTooLarge
    case http(Int), transport(Int), failed
    case checkpointMismatch, historyChanged, alreadyRunning

    static func reason(_ error: Error) -> Self {
        if let stop = error as? Self { return stop }
        if let status = error as? HTTPStatusError { return .http(status.code) }
        let value = error as NSError
        if value.domain == NSURLErrorDomain { return .transport(value.code) }
        return .failed
    }
    var text: String {
        switch self {
        case .timeout: return "达到本段同步时限，可继续未完成分页"
        case .pageLimit: return "达到每年分页上限"
        case .repeatedPage: return "检测到重复页或分页停滞"
        case .responseUnrecognized: return "响应字段无法识别"
        case .responseTooLarge: return "响应超过安全大小上限"
        case .http(let code): return "HTTP \(code)"
        case .transport(let code): return "网络传输错误 (\(code))"
        case .failed: return "读取失败（未知错误）"
        case .checkpointMismatch: return "账号或年份范围已变更，请重新同步"
        case .historyChanged: return "最新分页内容已变化，请重新同步刷新购买记录"
        case .alreadyRunning: return "上一段同步尚未停止"
        }
    }
}

struct CommerceSyncIssue: Sendable, Equatable {
    let year: Int?
    let page: Int?
    let reason: CommerceSyncStop
}

struct CommerceSyncProgress: Sendable {
    var invoices: [PurchaseLedgerInvoice] = []
    var pages = 0
    var completedYears = 0
    var totalYears = 0
    var year: Int?
    var page: Int?
    var unknownItems = 0
    var issues: [CommerceSyncIssue] = []
    var complete = false
    var lineCount: Int { invoices.reduce(0) { $0 + $1.lines.count } }
    var status: String {
        let scope = "\(completedYears)/\(totalYears) 年，\(pages) 页，已识别 \(lineCount) 条内购/订阅"
        let position = year.map { "；\($0) 年第 \(page ?? 1) 页" } ?? ""
        let stops = issues.map { issue in
            (issue.year.map { "\($0) 年：" } ?? "") + issue.reason.text
        }.joined(separator: "；")
        if !stops.isEmpty { return "部分结果：\(scope)。停止原因：\(stops)" }
        if complete {
            if unknownItems > 0 { return "已读完分页：\(scope)；另有 \(unknownItems) 条明细无法识别，不能据此认定完整账单。" }
            return lineCount == 0 ? "已读完分页，已识别范围内内购/订阅为 0 条（非完整账单保证）。" : "已读完分页：\(scope)（仅已识别字段）。"
        }
        return "正在同步：\(scope)\(position)"
    }
}

/// Owns verified pages independently of the success of their year or its later requests.
@MainActor
final class CommerceSync {
    typealias Fetch = @Sendable (_ year: Int, _ page: Int) async throws -> Data
    typealias Report = @MainActor @Sendable (CommerceSyncProgress) async -> Void
    private var value = CommerceSyncProgress()
    private let policy: CommerceSyncPolicy
    private let initialReport: Report?
    private var report: Report?
    private struct YearState {
        var nextPage = 1
        var seenOrders = Set<String>()
        var fingerprints = Set<Data>()
        var complete = false
    }
    private var states: [Int: YearState] = [:]
    private var yearPriority: [Int] = []
    private var scope: (account: String, years: [Int])?
    private var firstPage: (identity: Data, complete: Bool)?
    private var running = false
    private var authenticationStop: CommerceSyncStop?
    private(set) var invalidated = false
    // View-owned transport state: never copied to AppleService's persistent-cookie path.
    var ledgerCookie: String?
    var ledgerPod: String?
    var progress: CommerceSyncProgress { value }
    var canContinue: Bool { !invalidated && scope != nil && !value.complete }

    init(policy: CommerceSyncPolicy = CommerceSyncPolicy(), report: Report? = nil) {
        self.policy = policy
        self.initialReport = report
    }

    func invalidate() {
        invalidated = true
        states = [:]; yearPriority = []; scope = nil; firstPage = nil
        value = CommerceSyncProgress()
        ledgerCookie = nil; ledgerPod = nil
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        guard !invalidated else { throw CancellationError() }
        if let authenticationStop { throw authenticationStop }
    }

    func run(years: [Int], accountID: String = "", report: Report? = nil,
             fetch: @escaping Fetch) async throws -> CommerceSyncProgress {
        try Task.checkCancellation()
        guard !invalidated else { throw CancellationError() }
        guard !running else { throw CommerceSyncStop.alreadyRunning }
        guard Set(years).count == years.count else { throw CommerceSyncStop.checkpointMismatch }
        if let scope {
            guard scope.account == accountID, scope.years == years else { throw CommerceSyncStop.checkpointMismatch }
        } else {
            scope = (accountID, years)
            states = Dictionary(uniqueKeysWithValues: years.map { ($0, YearState()) })
            yearPriority = years
        }
        running = true
        authenticationStop = nil
        self.report = report ?? initialReport
        defer { running = false; self.report = nil }
        value.totalYears = years.count
        value.issues = []
        await self.report?(value)
        do {
            try await withThrowingTaskGroup(of: Void.self) { race in
                race.addTask { try await self.readYears(years, fetch: fetch) }
                let timeout = policy.timeout
                race.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000))
                    throw CommerceSyncStop.timeout
                }
                defer { race.cancelAll() }
                _ = try await race.next()
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if !value.issues.contains(where: { $0.reason == .reason(error) }) {
                value.issues.append(CommerceSyncIssue(year: nil, page: nil, reason: .reason(error)))
            }
        }
        try Task.checkCancellation()
        guard !invalidated else { throw CancellationError() }
        value.complete = value.completedYears == years.count && value.issues.isEmpty
        await self.report?(value)
        return value
    }

    private func readYears(_ years: [Int], fetch: @escaping Fetch) async throws {
        guard let first = years.first, !value.complete else { return }
        if let firstPage {
            // A resume validates the handshake, but never re-ingests/recounts page one.
            let data = try await fetch(first, 1)
            try checkActive()
            guard data.count <= policy.maxPageBytes else { throw CommerceSyncStop.responseTooLarge }
            var seen = Set<String>()
            let parsed: CommercePurchaseHistory.PageResult
            do { parsed = try CommercePurchaseHistory.parsePage(data, seenOrderIDs: &seen, requireCompletionFlag: true) }
            catch { throw CommerceSyncStop.responseUnrecognized }
            guard try Self.contentIdentity(data) == firstPage.identity,
                  parsed.isComplete == firstPage.complete else { throw CommerceSyncStop.historyChanged }
        } else {
            // Only the newest first page is serial: settle pod/cookies, not the whole year.
            _ = try await readPage(first, fetch: fetch)
            guard self.firstPage != nil else { return }
        }
        try checkActive()
        // One request per year in flight. Remember dispatch order across segments,
        // so canceled slow pages cannot monopolize every new segment's workers.
        var queue = yearPriority.filter { states[$0]?.complete == false }
        try await withThrowingTaskGroup(of: Int?.self) { group in
            var index = 0
            @MainActor func enqueue() {
                let year = queue[index]
                index += 1
                // Rotate on assignment, not success. This never moves the page cursor.
                yearPriority.removeAll { $0 == year }
                yearPriority.append(year)
                group.addTask { try await self.readPage(year, fetch: fetch) ? year : nil }
            }
            for _ in 0..<min(max(1, policy.concurrency), queue.count) { enqueue() }
            do {
                while let result = try await group.next() {
                    try checkActive()
                    if let year = result { queue.append(year) }
                    if index < queue.count { enqueue() }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// Cursor, repeat detector and invoices commit together, only after a valid read/parse.
    private func readPage(_ year: Int, fetch: @escaping Fetch) async throws -> Bool {
        guard var state = states[year], !state.complete else { return false }
        let page = state.nextPage
        do {
            try checkActive()
            guard page <= max(1, policy.maxPagesPerYear) else { throw CommerceSyncStop.pageLimit }
            value.year = year; value.page = page
            await report?(value)
            try checkActive()
            let data = try await fetch(year, page)
            try checkActive()
            guard data.count <= policy.maxPageBytes else { throw CommerceSyncStop.responseTooLarge }
            let parsed: CommercePurchaseHistory.PageResult
            do { parsed = try CommercePurchaseHistory.parsePage(data, seenOrderIDs: &state.seenOrders, requireCompletionFlag: true) }
            catch { throw CommerceSyncStop.responseUnrecognized }
            let identity = try Self.contentIdentity(data)
            // Terminal completion is authoritative; fingerprint page one as well.
            if !parsed.isComplete, state.fingerprints.contains(identity) { throw CommerceSyncStop.repeatedPage }
            try checkActive()
            state.fingerprints.insert(identity)
            state.nextPage += 1
            state.complete = parsed.isComplete
            let merged = CommercePurchaseHistory.mergeLedgerInvoices(value.invoices + parsed.ledgerInvoices)
            states[year] = state
            if year == scope?.years.first, page == 1 { firstPage = (identity, parsed.isComplete) }
            value.invoices = merged
            value.pages += 1
            value.unknownItems += Self.unrecognizedItems(data, recognizedLines: parsed.ledgerInvoices.reduce(0) { $0 + $1.lines.count })
            value.completedYears = states.values.filter(\.complete).count
            await report?(value)
            return !parsed.isComplete
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let reason = CommerceSyncStop.reason(error)
            let denied = reason == .http(401) || reason == .http(403)
            if denied { authenticationStop = reason }
            if !denied || !value.issues.contains(where: { $0.reason == reason }) {
                value.issues.append(CommerceSyncIssue(year: year, page: page, reason: reason))
            }
            await report?(value)
            if denied { throw reason }
            return false
        }
    }
    private static func contentIdentity(_ data: Data) throws -> Data {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (root["data"] as? [String: Any])?["attributes"] as? [String: Any],
              let purchases = attrs["purchases"] as? [[String: Any]] else { throw CommerceSyncStop.responseUnrecognized }
        // Compare purchase contents, not only item IDs: a split order may add fields on a later page.
        let canonical = try JSONSerialization.data(withJSONObject: purchases, options: [.sortedKeys])
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: canonical))
        #else
        // Portable Linux regression compares the same canonical contents without an SDK crypto module.
        return canonical
        #endif
    }

    private static func unrecognizedItems(_ data: Data, recognizedLines: Int) -> Int {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (root["data"] as? [String: Any])?["attributes"] as? [String: Any],
              let purchases = attrs["purchases"] as? [[String: Any]] else { return 0 }
        let nonApps = purchases.reduce(0) { total, invoice in
            let items = invoice["items"] as? [[String: Any]] ?? []
            return total + items.filter {
                !CommercePurchaseHistory.isAppKind(String(describing: $0["kind"] ?? ""))
            }.count
        }
        return max(0, nonApps - recognizedLines)
    }
}


/// Response-only Cookie mutations for ledger requests. It deliberately never
/// returns the request-start Cookie snapshot, avoiding stale whole-string writes
/// after concurrent year requests complete out of order.
struct LedgerCookieUpdates: Sendable {
    struct Mutation: Sendable {
        let name: String
        let value: String?
    }
    private(set) var mutations: [Mutation] = []

    mutating func absorb(_ response: HTTPURLResponse, now: Date = Date()) {
        guard let url = response.url else { return }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            fields[String(describing: key)] = String(describing: value)
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            let maxAge = cookie.properties?[.maximumAge].flatMap { Int(String(describing: $0)) }
            let deleted = cookie.value.isEmpty || (maxAge.map { $0 <= 0 } ?? false)
                || (cookie.expiresDate.map { $0 <= now } ?? false)
            mutations.append(Mutation(name: cookie.name, value: deleted ? nil : cookie.value))
        }
    }

    func applying(to existing: String) -> String {
        var names: [String] = []
        var values: [String: String] = [:]
        for part in existing.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else { continue }
            let name = String(pair[..<equals])
            if values[name] == nil { names.append(name) }
            values[name] = String(pair[pair.index(after: equals)...])
        }
        for mutation in mutations {
            if let value = mutation.value {
                if values[mutation.name] == nil { names.append(mutation.name) }
                values[mutation.name] = value
            } else {
                values[mutation.name] = nil
                names.removeAll { $0 == mutation.name }
            }
        }
        return names.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }
}
