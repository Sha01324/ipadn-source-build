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
    case persistenceFailed, storageCorrupt, storageConflict

    var isStorageError: Bool { self == .persistenceFailed || self == .storageCorrupt || self == .storageConflict }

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
        case .historyChanged: return "最新年份在重读期间再次变化，旧结果保留，可继续重读该年"
        case .alreadyRunning: return "上一段同步尚未停止"
        case .persistenceFailed: return "账单保存失败，本页未提交，请检查存储后继续"
        case .storageCorrupt: return "账单缓存损坏，未覆盖原文件"
        case .storageConflict: return "账单已由另一同步更新，请重新载入"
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
    var isPersisted = false
    var refreshingLatest = false
    var consistencyChanged = false
    var diagnostics: CommercePurchaseHistory.PageDiagnostics?
    var hasLegacyUncountedPages = false
    var lineCount: Int { invoices.reduce(0) { $0 + $1.lines.count } }
    var status: String {
        let scope = "\(completedYears)/\(totalYears) 年，\(pages) 页，已识别 \(lineCount) 条内购/订阅"
        let position = year.map { "；\($0) 年第 \(page ?? 1) 页" } ?? ""
        let stops = issues.map { issue in
            (issue.year.map { "\($0) 年：" } ?? "") + issue.reason.text
        }.joined(separator: "；")
        let unknown = unknownItems > 0 ? "；另有至少 \(unknownItems) 条观察明细无法识别，不能据此认定完整账单" : ""
        let consistency = consistencyChanged ? "；已检测到内容变化，保留已确认行并沿游标继续；可能有遗漏或旧行" : ""
        let counts: String
        if let d = diagnostics {
            counts = "；已提交分页诊断：订单 \(d.rawOrders)，明细 \(d.rawItems)，App \(d.appItems)，识别 \(d.recognizedItems)，未知类型 \(d.unknownKindItems)，缺订单 \(d.missingOrderItems)，缺名称 \(d.missingNameItems)，空订单 \(d.emptyOrders)"
        } else { counts = "；分页诊断未采集" }
        let note = unknown + consistency + counts + (hasLegacyUncountedPages ? "；部分历史页诊断未采集" : "") + "；offset 分页非快照，不保证全量一致"
        if !stops.isEmpty { return "部分结果：\(scope)。停止原因：\(stops)" + note }
        if complete { return "已读完分页：\(scope)（仅已识别范围，非完整账单保证）" + note }
        return "正在同步：\(scope)\(position)" + (refreshingLatest ? "；最新年重读中，保留并合并已确认行" : "") + note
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
    private struct Head: Codable { var identity: Data; var complete: Bool }
    private struct Visible: Codable {
        var invoices: [PurchaseLedgerInvoice]
        var unknown: Int
    }
    private struct YearState: Codable {
        var nextPage = 1
        var seenOrders = Set<String>()
        var fingerprints = Set<Data>()
        var complete = false
        var invoices: [PurchaseLedgerInvoice] = []
        var unknown = 0
        var head: Head?
        // Old confirmed business rows stay visible until the replacement finishes and its head is rechecked.
        var retained: Visible?
        var awaitingVerification = false
        // Optional fields decode v1 checkpoints without inventing historical counts.
        var diagnostics: CommercePurchaseHistory.PageDiagnostics?
        var consistencyChanged: Bool?
        var hasLegacyUncountedPages: Bool?
        var visible: Visible {
            Visible(invoices: CommercePurchaseHistory.mergeLedgerInvoices((retained?.invoices ?? []) + invoices),
                    unknown: max(retained?.unknown ?? 0, unknown))
        }
    }
    private struct Checkpoint: Codable {
        var version = 1
        var accountKey: String
        var revision = UUID().uuidString
        var years: [Int] = []
        var states: [Int: YearState] = [:]
        var priority: [Int] = []
    }
    private struct Envelope: Codable { var payload: Data; var digest: Data }
    private struct Storage { var url: URL; var accountKey: String; var revision: String? }
    private var checkpoint = Checkpoint(accountKey: "")
    private var scope: (account: String, years: [Int])?
    private var storage: Storage?
    private var running = false
    private var authenticationStop: CommerceSyncStop?
    private(set) var invalidated = false
    // Authentication is deliberately memory-only, including after restoration.
    var ledgerCookie: String?
    var ledgerPod: String?
    var progress: CommerceSyncProgress { value }
    var canContinue: Bool { !invalidated && scope != nil && !value.complete }

    init(policy: CommerceSyncPolicy = CommerceSyncPolicy(), report: Report? = nil) {
        self.policy = policy
        self.initialReport = report
    }

    static func restoring(accountID: String) throws -> CommerceSync {
        try restoring(accountID: accountID, policy: CommerceSyncPolicy(), directory: cacheDirectory())
    }

    // Directory and policy injection are for portable production-source regression only.
    static func restoring(accountID: String, policy: CommerceSyncPolicy, directory: URL) throws -> CommerceSync {
        let key = accountKey(accountID)
        let url = directory.appendingPathComponent(key + ".json")
        let saved = try load(url, accountKey: key)
        let sync = CommerceSync(policy: policy)
        sync.storage = Storage(url: url, accountKey: key, revision: saved?.revision)
        if let saved {
            sync.checkpoint = saved
            sync.scope = (accountID, saved.years)
            sync.updateProgress()
        }
        return sync
    }

    static func savedInvoices(accountID: String) throws -> [PurchaseLedgerInvoice] {
        try savedInvoices(accountID: accountID, directory: cacheDirectory())
    }

    static func savedInvoices(accountID: String, directory: URL) throws -> [PurchaseLedgerInvoice] {
        let key = accountKey(accountID)
        guard let saved = try load(directory.appendingPathComponent(key + ".json"), accountKey: key) else { return [] }
        return visibleInvoices(saved)
    }

    private static func cacheDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("CommerceLedger", isDirectory: true)
    }

    private static func accountKey(_ accountID: String) -> String {
        digest(Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func load(_ url: URL, accountKey: String) throws -> Checkpoint? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
            throw CommerceSyncStop.persistenceFailed
        }
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard digest(envelope.payload) == envelope.digest else { throw CommerceSyncStop.storageCorrupt }
            let saved = try JSONDecoder().decode(Checkpoint.self, from: envelope.payload)
            guard saved.version == 1, saved.accountKey == accountKey, !saved.revision.isEmpty,
                  Set(saved.years).count == saved.years.count,
                  Set(saved.states.keys) == Set(saved.years),
                  saved.priority.count == saved.years.count, Set(saved.priority) == Set(saved.years),
                  saved.states.values.allSatisfy({ state in
                      state.nextPage >= 1 && state.unknown >= 0 &&
                      (state.nextPage == 1 ? state.head == nil : state.head != nil) &&
                      (!state.complete || !state.awaitingVerification) &&
                      (!state.awaitingVerification || state.retained != nil) &&
                      state.fingerprints.allSatisfy { $0.count == 32 }
                  }) else { throw CommerceSyncStop.storageCorrupt }
            return saved
        } catch { throw CommerceSyncStop.storageCorrupt }
    }

    // No await: business rows, cursor, repeat detector and fairness share one atomic commit.
    private func commit(_ proposed: Checkpoint) throws {
        var next = proposed
        if var storage {
            let current = try Self.load(storage.url, accountKey: storage.accountKey)
            guard current?.revision == storage.revision else { throw CommerceSyncStop.storageConflict }
            next.revision = UUID().uuidString
            do {
                let payload = try JSONEncoder().encode(next)
                let bytes = try JSONEncoder().encode(Envelope(payload: payload, digest: Self.digest(payload)))
                let directory = storage.url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                #if os(iOS)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
                try bytes.write(to: storage.url, options: [.atomic, .completeFileProtection])
                #else
                try bytes.write(to: storage.url, options: .atomic)
                #endif
            } catch { throw CommerceSyncStop.persistenceFailed }
            storage.revision = next.revision
            self.storage = storage
        }
        checkpoint = next
        updateProgress()
    }

    private static func visibleInvoices(_ checkpoint: Checkpoint) -> [PurchaseLedgerInvoice] {
        CommercePurchaseHistory.mergeLedgerInvoices(checkpoint.years.flatMap { checkpoint.states[$0]?.visible.invoices ?? [] })
    }

    private func updateProgress() {
        value.invoices = Self.visibleInvoices(checkpoint)
        value.pages = checkpoint.states.values.reduce(0) { $0 + $1.nextPage - 1 }
        value.completedYears = checkpoint.states.values.filter(\.complete).count
        value.totalYears = checkpoint.years.count
        value.unknownItems = checkpoint.states.values.reduce(0) { $0 + $1.visible.unknown }
        value.refreshingLatest = checkpoint.states.values.contains { $0.retained != nil }
        value.consistencyChanged = checkpoint.states.values.contains { $0.consistencyChanged == true }
        let measured = checkpoint.states.values.compactMap(\.diagnostics)
        value.diagnostics = measured.isEmpty ? nil : measured.reduce(CommercePurchaseHistory.PageDiagnostics(), Self.addDiagnostics)
        value.hasLegacyUncountedPages = checkpoint.states.values.contains {
            $0.hasLegacyUncountedPages == true || ($0.nextPage > 1 && $0.diagnostics == nil)
        }
        value.isPersisted = storage != nil
        value.complete = value.completedYears == value.totalYears && value.issues.isEmpty
    }

    private func replayLatest(_ source: Checkpoint) -> Checkpoint {
        guard let year = source.years.max() else { return source }
        return replayYear(source, year: year)
    }

    private func replayYear(_ source: Checkpoint, year: Int) -> Checkpoint {
        var next = source
        guard let old = next.states[year] else { return next }
        var replacement = YearState()
        replacement.retained = old.visible
        replacement.consistencyChanged = old.consistencyChanged
        replacement.hasLegacyUncountedPages = old.hasLegacyUncountedPages == true || (old.nextPage > 1 && old.diagnostics == nil)
        next.states[year] = replacement
        next.priority.removeAll { $0 == year }
        next.priority.insert(year, at: 0)
        return next
    }

    func refreshLatest() throws {
        guard !invalidated else { throw CancellationError() }
        guard !running else { throw CommerceSyncStop.alreadyRunning }
        guard let latest = checkpoint.years.max() else { return }
        // Repeated refresh taps resume an existing pass rather than destroy its cursor.
        guard checkpoint.states[latest]?.retained == nil else { return }
        try commit(replayLatest(checkpoint))
        value.issues = []
        value.complete = false
    }

    func invalidate() {
        invalidated = true
        checkpoint = Checkpoint(accountKey: ""); scope = nil; storage = nil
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
        try checkActiveForRun()
        guard Set(years).count == years.count else { throw CommerceSyncStop.checkpointMismatch }
        if let storage, storage.accountKey != Self.accountKey(accountID) { throw CommerceSyncStop.checkpointMismatch }
        if let scope {
            guard scope.account == accountID else { throw CommerceSyncStop.checkpointMismatch }
            if scope.years != years {
                // Natural-year rollover only extends the existing scope. Never discard old
                // confirmed rows, cursors, refresh staging or the persisted fairness order.
                guard let latest = scope.years.max(), years.count > scope.years.count,
                      Array(years.suffix(scope.years.count)) == scope.years else {
                    throw CommerceSyncStop.checkpointMismatch
                }
                let added = Array(years.prefix(years.count - scope.years.count))
                guard added.allSatisfy({ $0 > latest }),
                      added.reversed().enumerated().allSatisfy({ $0.element - latest == $0.offset + 1 }) else {
                    throw CommerceSyncStop.checkpointMismatch
                }
                var next = checkpoint
                next.years = years
                next.priority = added + next.priority
                for year in added { next.states[year] = YearState() }
                try commit(next)
                self.scope = (accountID, years)
            }
        } else {
            var next = Checkpoint(accountKey: Self.accountKey(accountID))
            next.years = years; next.priority = years
            next.states = Dictionary(uniqueKeysWithValues: years.map { ($0, YearState()) })
            try commit(next)
            scope = (accountID, years)
        }
        running = true
        authenticationStop = nil
        self.report = report ?? initialReport
        defer { running = false; self.report = nil }
        value.issues = []
        updateProgress()
        await self.report?(value)
        // Empty and finished queues must not wait for the timeout child.
        if value.complete { return value }
        do {
            try await withThrowingTaskGroup(of: Void.self) { race in
                race.addTask { try await self.readYears(fetch: fetch) }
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
            let reason = CommerceSyncStop.reason(error)
            if !value.issues.contains(where: { $0.reason == reason }) {
                value.issues.append(CommerceSyncIssue(year: nil, page: nil, reason: reason))
            }
            value.complete = false
            await self.report?(value)
            if reason.isStorageError { throw reason }
        }
        try Task.checkCancellation()
        guard !invalidated else { throw CancellationError() }
        value.complete = value.completedYears == years.count && value.issues.isEmpty
        await self.report?(value)
        return value
    }

    private func checkActiveForRun() throws {
        try Task.checkCancellation()
        guard !invalidated else { throw CancellationError() }
        guard !running else { throw CommerceSyncStop.alreadyRunning }
    }
    private func parsedPage(_ data: Data, state: inout YearState) throws -> CommercePurchaseHistory.PageResult {
        guard data.count <= policy.maxPageBytes else { throw CommerceSyncStop.responseTooLarge }
        do { return try CommercePurchaseHistory.parsePage(data, seenOrderIDs: &state.seenOrders, requireCompletionFlag: true) }
        catch { throw CommerceSyncStop.responseUnrecognized }
    }

    private func readYears(fetch: @escaping Fetch) async throws {
        guard let latest = checkpoint.years.max() else { return }
        if let head = checkpoint.states[latest]?.head {
            let data = try await fetch(latest, 1)
            try checkActive()
            var scratch = YearState()
            let parsed = try parsedPage(data, state: &scratch)
            if try Self.contentIdentity(data) != head.identity || parsed.isComplete != head.complete {
                // An offset feed is not a snapshot: retain cursor and every observed business row.
                try observeChangedHead(latest, data: data, parsed: parsed)
            }
            if checkpoint.states[latest]?.awaitingVerification == true {
                try promote(latest)
            }
        } else {
            _ = try await readPage(latest, fetch: fetch)
            guard checkpoint.states[latest]?.head != nil else { return }
        }
        try checkActive()
        let failedYears = Set(value.issues.compactMap(\.year))
        var queue = checkpoint.priority.filter { checkpoint.states[$0]?.complete == false && !failedYears.contains($0) }
        try await withThrowingTaskGroup(of: Int?.self) { group in
            var index = 0
            @MainActor func enqueue() throws {
                let year = queue[index]
                index += 1
                // Assignment survives timeout/restart, but never advances an unconfirmed cursor.
                var next = checkpoint
                next.priority.removeAll { $0 == year }
                next.priority.append(year)
                try commit(next)
                group.addTask { try await self.readPage(year, fetch: fetch) ? year : nil }
            }
            for _ in 0..<min(max(1, policy.concurrency), queue.count) { try enqueue() }
            do {
                while let result = try await group.next() {
                    try checkActive()
                    if let year = result { queue.append(year) }
                    if index < queue.count { try enqueue() }
                }
            } catch { group.cancelAll(); throw error }
        }
    }

    private static func addDiagnostics(_ a: CommercePurchaseHistory.PageDiagnostics, _ b: CommercePurchaseHistory.PageDiagnostics) -> CommercePurchaseHistory.PageDiagnostics {
        var result = a
        result.rawOrders += b.rawOrders; result.rawItems += b.rawItems
        result.appItems += b.appItems; result.recognizedItems += b.recognizedItems
        result.unknownKindItems += b.unknownKindItems; result.missingOrderItems += b.missingOrderItems
        result.missingNameItems += b.missingNameItems; result.emptyOrders += b.emptyOrders
        return result
    }

    private func observeChangedHead(_ year: Int, data: Data, parsed: CommercePurchaseHistory.PageResult) throws {
        var next = checkpoint
        guard var state = next.states[year] else { throw CommerceSyncStop.checkpointMismatch }
        state.consistencyChanged = true
        state.invoices = CommercePurchaseHistory.mergeLedgerInvoices(state.invoices + parsed.ledgerInvoices)
        // Audits are not cursor pages; don't recount them in page diagnostics or totals.
        state.unknown = max(state.unknown, parsed.diagnostics.unknownKindItems + parsed.diagnostics.missingOrderItems + parsed.diagnostics.missingNameItems)
        next.states[year] = state
        try commit(next)
    }

    private func promote(_ year: Int) throws {
        var next = checkpoint
        guard var state = next.states[year], state.awaitingVerification else { return }
        state.invoices = state.visible.invoices
        state.unknown = state.visible.unknown
        state.retained = nil
        state.awaitingVerification = false
        state.complete = true
        next.states[year] = state
        try commit(next)
    }

    private func verifyReplacement(_ year: Int, fetch: @escaping Fetch) async throws {
        guard let head = checkpoint.states[year]?.head else { throw CommerceSyncStop.checkpointMismatch }
        let data = try await fetch(year, 1)
        try checkActive()
        var scratch = YearState()
        let parsed = try parsedPage(data, state: &scratch)
        if try Self.contentIdentity(data) != head.identity || parsed.isComplete != head.complete {
            // A moving head cannot invalidate already confirmed offsets or force an endless replay.
            try observeChangedHead(year, data: data, parsed: parsed)
        }
        try promote(year)
    }

    private func acceptPage(_ year: Int, data: Data, fetch: @escaping Fetch) async throws -> Bool {
        guard var state = checkpoint.states[year] else { throw CommerceSyncStop.checkpointMismatch }
        let page = state.nextPage
        let parsed = try parsedPage(data, state: &state)
        let identity = try Self.contentIdentity(data)
        if !parsed.isComplete, state.fingerprints.contains(identity) { throw CommerceSyncStop.repeatedPage }
        try checkActive()
        state.fingerprints.insert(identity)
        state.nextPage += 1
        state.invoices = CommercePurchaseHistory.mergeLedgerInvoices(state.invoices + parsed.ledgerInvoices)
        if page > 1 && state.diagnostics == nil { state.hasLegacyUncountedPages = true }
        state.diagnostics = Self.addDiagnostics(state.diagnostics ?? CommercePurchaseHistory.PageDiagnostics(), parsed.diagnostics)
        state.unknown += parsed.diagnostics.unknownKindItems + parsed.diagnostics.missingOrderItems + parsed.diagnostics.missingNameItems
        if page == 1 { state.head = Head(identity: identity, complete: parsed.isComplete) }
        state.awaitingVerification = parsed.isComplete && state.retained != nil
        state.complete = parsed.isComplete && !state.awaitingVerification
        var next = checkpoint
        next.states[year] = state
        try commit(next)
        await report?(value)
        if state.awaitingVerification {
            try await verifyReplacement(year, fetch: fetch)
            await report?(value)
        }
        return !parsed.isComplete
    }

    private func readPage(_ year: Int, suppliedData: Data? = nil, fetch: @escaping Fetch) async throws -> Bool {
        guard let state = checkpoint.states[year], !state.complete else { return false }
        let page = state.nextPage
        do {
            try checkActive()
            if state.awaitingVerification {
                try await verifyReplacement(year, fetch: fetch)
                await report?(value)
                return false
            }
            guard page <= max(1, policy.maxPagesPerYear) else { throw CommerceSyncStop.pageLimit }
            value.year = year; value.page = page
            await report?(value)
            try checkActive()
            let data: Data
            if let suppliedData { data = suppliedData } else { data = try await fetch(year, page) }
            try checkActive()
            return try await acceptPage(year, data: data, fetch: fetch)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let reason = CommerceSyncStop.reason(error)
            let denied = reason == .http(401) || reason == .http(403)
            if denied { authenticationStop = reason }
            if !denied || !value.issues.contains(where: { $0.reason == reason }) {
                value.issues.append(CommerceSyncIssue(year: year, page: page, reason: reason))
            }
            await report?(value)
            if denied || reason.isStorageError { throw reason }
            return false
        }
    }
    private static func digest(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        // Same SHA-256 on portable Linux: never persist canonical response bytes as a fallback.
        let k: [UInt32] = [
            0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
            0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
            0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
            0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
            0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
            0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
            0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
            0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]
        func r(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var bytes = [UInt8](data)
        let bits = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for n in (0..<8).reversed() { bytes.append(UInt8(truncatingIfNeeded: bits >> (n * 8))) }
        var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]
        for offset in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = offset + i * 4
                w[i] = UInt32(bytes[j]) << 24 | UInt32(bytes[j+1]) << 16 | UInt32(bytes[j+2]) << 8 | UInt32(bytes[j+3])
            }
            for i in 16..<64 {
                let x = w[i-15], y = w[i-2]
                w[i] = w[i-16] &+ (r(x,7) ^ r(x,18) ^ (x >> 3)) &+ w[i-7] &+ (r(y,17) ^ r(y,19) ^ (y >> 10))
            }
            var a=h[0], b=h[1], c=h[2], d=h[3], e=h[4], f=h[5], g=h[6], z=h[7]
            for i in 0..<64 {
                let t1 = z &+ (r(e,6) ^ r(e,11) ^ r(e,25)) &+ ((e & f) ^ (~e & g)) &+ k[i] &+ w[i]
                let t2 = (r(a,2) ^ r(a,13) ^ r(a,22)) &+ ((a & b) ^ (a & c) ^ (b & c))
                z=g; g=f; f=e; e=d &+ t1; d=c; c=b; b=a; a=t1 &+ t2
            }
            h = zip(h, [a,b,c,d,e,f,g,z]).map { $0 &+ $1 }
        }
        return Data(h.flatMap { x in [UInt8(truncatingIfNeeded: x >> 24), UInt8(truncatingIfNeeded: x >> 16), UInt8(truncatingIfNeeded: x >> 8), UInt8(truncatingIfNeeded: x)] })
        #endif
    }
    private static func contentIdentity(_ data: Data) throws -> Data {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (root["data"] as? [String: Any])?["attributes"] as? [String: Any],
              let purchases = attrs["purchases"] as? [[String: Any]] else { throw CommerceSyncStop.responseUnrecognized }
        // Compare purchase contents, not only item IDs: a split order may add fields on a later page.
        let canonical = try JSONSerialization.data(withJSONObject: purchases, options: [.sortedKeys])
        return digest(canonical)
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
