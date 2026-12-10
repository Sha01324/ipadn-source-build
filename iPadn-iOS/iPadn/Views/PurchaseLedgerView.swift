import SwiftUI
import UniformTypeIdentifiers

struct PurchaseLedgerView: View {
    @EnvironmentObject private var apple: AppleService
    @State private var invoices: [PurchaseLedgerInvoice] = []
    @State private var status = ""
    @State private var syncing = false
    @State private var importing = false
    @State private var share: SharedFile?
    @State private var request: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var checkpoint: CommerceSync?

    private var accountName: String { apple.active?.name ?? "未登录" }

    var body: some View {
        List {
            Section {
                HStack {
                    Label(accountName, systemImage: "person.crop.circle")
                    Spacer()
                    if syncing {
                        Button("取消同步") { cancelSync() }
                    } else if checkpoint?.canContinue == true {
                        Button("继续未完成分页") { sync(resume: true) }
                            .disabled(apple.active == nil)
                    } else {
                        Button(checkpoint == nil ? "同步当前账号" : "重新同步") { sync() }
                            .disabled(apple.active == nil)
                    }
                }
                if checkpoint != nil, !syncing {
                    Button("重新同步（刷新最新购买）") { sync() }
                        .disabled(apple.active == nil)
                }
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                Text("每段同步预算 120 秒，到时取消仍需等待当前请求退出。继续会核对最新年首批握手，但不重计已确认页；离页或切换账号会清除内存进度。分页不是服务端快照，期间新增或变动可能造成遗漏，请重新同步刷新最新购买。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("内购与订阅") {
                if invoices.isEmpty {
                    Label(syncing ? "等待账单分页响应…" : "尚无已识别的内购或订阅明细", systemImage: "receipt").foregroundStyle(.secondary)
                } else {
                    ForEach(invoices) { invoice in
                        DisclosureGroup {
                            ForEach(invoice.lines) { line in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(line.name)
                                    HStack {
                                        if let kind = line.kind { Text(kind) }
                                        if let date = line.date { Text("明细日期：\(date)") }
                                        if let amount = line.amount { Text(amount) }
                                    }
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(invoice.order ?? invoice.id)
                                if let date = invoice.date { Text("发票日期：\(date)").font(.caption).foregroundStyle(.secondary) }
                                Text(Self.detailDateSummary(invoice)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("内购与订阅")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Menu("更多") {
                    Button("导入单批 JSON", systemImage: "doc.badge.arrow.up") { importing = true }
                        .disabled(syncing)
                    Button("导出 CSV", systemImage: "square.and.arrow.up") { exportCSV() }
                        .disabled(invoices.isEmpty || syncing)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .data], allowsMultipleSelection: false) { result in
            importJSON(result)
        }
        .sheet(item: $share) { file in
            ShareSheet(items: [file.url]).onDisappear { try? FileManager.default.removeItem(at: file.url) }
        }
        .onChange(of: apple.activeID) { _ in clearLedger() }
        .onDisappear { clearLedger() }
    }

    // Keep source dates verbatim: a line may fall back to its invoice date.
    static func detailDateSummary(_ invoice: PurchaseLedgerInvoice) -> String {
        var seen = Set<String>()
        let dates = invoice.lines.compactMap(\.date).filter { !$0.isEmpty && seen.insert($0).inserted }
        let count = "\(invoice.lines.count) 条明细"
        guard !dates.isEmpty else { return count + " · 明细日期未提供" }
        let suffix = dates.count > 3 ? " 等 \(dates.count) 个日期，展开查看" : "，展开查看"
        return count + " · 明细日期：" + dates.prefix(3).joined(separator: "、") + suffix
    }

    @MainActor private func clearLedger() {
        generation = UUID()
        request?.cancel(); request = nil
        checkpoint?.invalidate(); checkpoint = nil
        invoices = []; status = ""; syncing = false; share = nil
    }

    @MainActor private func sync(resume: Bool = false) {
        guard let accountID = apple.activeID, apple.active != nil, !syncing else { return }
        if !resume {
            checkpoint?.invalidate()
            checkpoint = CommerceSync()
            invoices = []
        }
        guard let session = checkpoint else { return }
        generation = UUID()
        let run = generation
        syncing = true
        status = resume ? "正在核对会话并继续未完成分页…（本段时限 120 秒）" : "正在检查当前会话并请求账单分页…（本段时限 120 秒）"
        request = Task {
            defer {
                if generation == run { syncing = false; request = nil }
            }
            do {
                let result = try await apple.syncPurchaseLedger(checkpoint: session) { progress in
                    guard !Task.isCancelled, generation == run, apple.activeID == accountID else { return }
                    invoices = progress.invoices
                    status = progress.status
                }
                guard !Task.isCancelled, generation == run, apple.activeID == accountID else { return }
                invoices = result.invoices
                status = result.status
            } catch {
                guard generation == run, apple.activeID == accountID else { return }
                invoices = session.progress.invoices
                if Task.isCancelled || error is CancellationError {
                    status = "已取消同步，已确认分页保留，可继续未完成分页；这不表示账号没有内购。"
                } else {
                    status = "账单读取停止：\(CommerceSyncStop.reason(error).text)。已确认分页保留；这不表示账号没有内购。"
                }
            }
        }
    }

    @MainActor private func cancelSync() {
        request?.cancel()
        status = "正在取消本段同步，已确认分页将保留…"
    }

    private func importJSON(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { throw PurchaseLedgerError.invalid }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let batch = try PurchaseLedgerParser.parse(Data(contentsOf: url))
            var accumulator = PurchaseLedgerAccumulator()
            try accumulator.ingest(batch)
            checkpoint?.invalidate(); checkpoint = nil
            invoices = accumulator.invoices
            status = "已导入单批 JSON：\(invoices.count) 笔。"
        } catch {
            status = "JSON 导入失败，请检查文件格式。"
        }
    }

    private func exportCSV() {
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("iPadn-Purchases-\(UUID().uuidString).csv")
            try PurchaseLedgerCSV.make(invoices, source: "当前账单").write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            share = SharedFile(url: url)
        } catch {
            status = "导出失败。"
        }
    }
}
