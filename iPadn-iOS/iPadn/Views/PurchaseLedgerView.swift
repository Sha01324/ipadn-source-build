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
    @State private var checkpointAccountID: String?
    @State private var visible = false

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
                        Button("继续未完成") { sync(resume: true) }
                            .disabled(apple.active == nil)
                    } else {
                        Button(checkpoint?.progress.pages == 0 ? "同步当前账号" : "刷新最新购买") { sync() }
                            .disabled(apple.active == nil || checkpoint == nil)
                    }
                }
                if checkpoint?.canContinue == true, !syncing {
                    Button("刷新最新购买") { sync() }
                        .disabled(apple.active == nil)
                }
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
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
                                Text(Self.invoiceTitle(invoice))
                                HStack {
                                    if invoice.lines.count > 1 { Text("\(invoice.lines.count) 项") }
                                    if let order = invoice.order, !order.isEmpty { Text("订单 \(order)") }
                                }.font(.caption).foregroundStyle(.secondary)
                                if let date = invoice.date, !date.isEmpty { Text(date).font(.caption).foregroundStyle(.secondary) }
                                let dates = Self.detailDateSummary(invoice)
                                if !dates.isEmpty { Text(dates).font(.caption).foregroundStyle(.secondary) }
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
        .onAppear { visible = true; restoreLedger() }
        .onChange(of: apple.activeID) { _ in
            if visible { restoreLedger() } else { detachLedger() }
        }
        .onDisappear { visible = false; detachLedger() }
    }

    static func invoiceTitle(_ invoice: PurchaseLedgerInvoice) -> String {
        var seen = Set<String>()
        let names = invoice.lines.map(\.name).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !names.isEmpty else { return "内购与订阅" }
        return names.prefix(2).joined(separator: "、") + (names.count > 2 ? " 等" : "")
    }

    static func errorReason(_ error: Error) -> String {
        (error as? CommerceSyncStop)?.text ?? error.localizedDescription
    }

    // Display only source text; a missing date stays blank.
    static func detailDateSummary(_ invoice: PurchaseLedgerInvoice) -> String {
        var seen = Set<String>()
        let dates = invoice.lines.compactMap(\.date).filter { !$0.isEmpty && $0 != invoice.date && seen.insert($0).inserted }
        guard !dates.isEmpty else { return "" }
        return dates.prefix(3).joined(separator: "、") + (dates.count > 3 ? "，展开查看" : "")
    }

    @MainActor private func detachLedger() {
        generation = UUID()
        request?.cancel(); request = nil
        // The running core owns confirmed-page saves, even after this page detaches.
        checkpoint = nil; checkpointAccountID = nil
        invoices = []; status = ""; syncing = false; share = nil
    }

    @MainActor private func restoreLedger() {
        detachLedger()
        guard let account = apple.active else { return }
        do {
            let session = try CommerceSync.restoring(accountID: account.id)
            checkpoint = session
            checkpointAccountID = account.id
            invoices = session.progress.invoices
            if session.progress.totalYears > 0 {
                status = session.progress.complete ? "已恢复已保存账单" : "已恢复已确认分页，可继续未完成"
            }
        } catch {
            status = "账单恢复失败：\(Self.errorReason(error))"
        }
    }

    @MainActor private func sync(resume: Bool = false) {
        guard let accountID = apple.active?.id, checkpointAccountID == accountID,
              !syncing, let session = checkpoint else { return }
        do {
            if !resume, session.progress.totalYears > 0 { try session.refreshLatest() }
        } catch {
            status = "无法刷新账单：\(Self.errorReason(error))"
            return
        }
        invoices = session.progress.invoices
        generation = UUID()
        let run = generation
        syncing = true
        status = resume ? "正在继续未完成分页…" : "正在读取最新购买…"
        request = Task {
            defer {
                if generation == run { syncing = false; request = nil }
            }
            do {
                let result = try await apple.syncPurchaseLedger(checkpoint: session) { [self] progress in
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
                    status = "已取消，已确认分页保留"
                } else {
                    status = "账单读取停止：\(Self.errorReason(error))。已确认分页保留"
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
            // Imported batches are view-only and never enter the account checkpoint.
            invoices = accumulator.invoices
            status = "已导入 \(invoices.count) 笔，仅本次查看"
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
