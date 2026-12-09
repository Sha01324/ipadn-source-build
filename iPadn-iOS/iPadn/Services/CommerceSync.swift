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

    static func reason(_ error: Error) -> Self {
        if let stop = error as? Self { return stop }
        if let status = error as? HTTPStatusError { return .http(status.code) }
        let value = error as NSError
        if value.domain == NSURLErrorDomain { return .transport(value.code) }
        return .failed
    }
    var text: String {
        switch self {
        case .timeout: return "达到整次同步时限"
        case .pageLimit: return "达到每年分页上限"
        case .repeatedPage: return "检测到重复页或分页停滞"
        case .responseUnrecognized: return "响应字段无法识别"
        case .responseTooLarge: return "响应超过安全大小上限"
        case .http(let code): return "HTTP \(code)"
        case .transport(let code): return "网络传输错误 (\(code))"
        case .failed: return "读取失败（未知错误）"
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
    private let report: Report?
    private var rawInvoices: [PurchaseLedgerInvoice] = []

    init(policy: CommerceSyncPolicy = CommerceSyncPolicy(), report: Report? = nil) {
        self.policy = policy
        self.report = report
    }

    func run(years: [Int], fetch: @escaping Fetch) async throws -> CommerceSyncProgress {
        value.totalYears = years.count
        try Task.checkCancellation()
        await report?(value)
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
            // URLSession can surface cancellation as URLError.cancelled instead of CancellationError.
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if !value.issues.contains(where: { $0.reason == .reason(error) }) {
                value.issues.append(CommerceSyncIssue(year: nil, page: nil, reason: .reason(error)))
            }
        }
        try Task.checkCancellation()
        value.complete = value.completedYears == years.count && value.issues.isEmpty
        await report?(value)
        return value
    }

    private func readYears(_ years: [Int], fetch: @escaping Fetch) async throws {
        guard let first = years.first else { return }
        // Let the initial cookie/pod handshake settle before parallel historical years.
        try await readYear(first, fetch: fetch)
        try Task.checkCancellation()
        let remaining = Array(years.dropFirst())
        try await withThrowingTaskGroup(of: Void.self) { group in
            var index = 0
            func enqueue() {
                let year = remaining[index]
                index += 1
                group.addTask { try await self.readYear(year, fetch: fetch) }
            }
            for _ in 0..<min(max(1, policy.concurrency), remaining.count) { enqueue() }
            do {
                while let _ = try await group.next() {
                    try Task.checkCancellation()
                    if index < remaining.count { enqueue() }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func readYear(_ year: Int, fetch: @escaping Fetch) async throws {
        var seenOrders = Set<String>()
        var fingerprints = Set<Data>()
        var page = 1
        do {
            while page <= max(1, policy.maxPagesPerYear) {
                try Task.checkCancellation()
                value.year = year; value.page = page
                await report?(value)
                let data = try await fetch(year, page)
                try Task.checkCancellation()
                guard data.count <= policy.maxPageBytes else { throw CommerceSyncStop.responseTooLarge }
                let parsed: CommercePurchaseHistory.PageResult
                do { parsed = try CommercePurchaseHistory.parsePage(data, seenOrderIDs: &seenOrders, requireCompletionFlag: true) }
                catch { throw CommerceSyncStop.responseUnrecognized }
                let identity = try Self.contentIdentity(data)
                // Terminal completion is authoritative; changing metadata cannot defeat cycle detection.
                if !parsed.isComplete, !fingerprints.insert(identity).inserted { throw CommerceSyncStop.repeatedPage }
                rawInvoices.append(contentsOf: parsed.ledgerInvoices)
                value.invoices = CommercePurchaseHistory.mergeLedgerInvoices(rawInvoices)
                value.pages += 1
                value.unknownItems += Self.unrecognizedItems(data, recognizedLines: parsed.ledgerInvoices.reduce(0) { $0 + $1.lines.count })
                if parsed.isComplete { value.completedYears += 1 }
                await report?(value)
                if parsed.isComplete { return }
                page += 1
            }
            throw CommerceSyncStop.pageLimit
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let reason = CommerceSyncStop.reason(error)
            value.issues.append(CommerceSyncIssue(year: year, page: page, reason: reason))
            await report?(value)
            if reason == .http(401) || reason == .http(403) { throw reason }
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
