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

    private var accountName: String { apple.active?.name ?? "未登录" }

    var body: some View {
        List {
            Section {
                HStack {
                    Label(accountName, systemImage: "person.crop.circle")
                    Spacer()
                    Button(syncing ? "同步中…" : "同步当前账号") { sync() }
                        .disabled(syncing || apple.active == nil)
                }
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("内购与订阅") {
                if invoices.isEmpty {
                    Label("暂无记录", systemImage: "receipt").foregroundStyle(.secondary)
                } else {
                    ForEach(invoices) { invoice in
                        DisclosureGroup {
                            ForEach(invoice.lines) { line in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(line.name)
                                    HStack {
                                        if let kind = line.kind { Text(kind) }
                                        if let date = line.date { Text(date) }
                                        if let amount = line.amount { Text(amount) }
                                    }
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(invoice.order ?? invoice.id)
                                if let date = invoice.date { Text(date).font(.caption).foregroundStyle(.secondary) }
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
        .onChange(of: apple.activeID) { _ in
            generation = UUID()
            request?.cancel(); request = nil
            invoices = []; status = ""; syncing = false; share = nil
        }
        .onDisappear {
            generation = UUID()
            request?.cancel(); request = nil
            syncing = false
        }
    }

    @MainActor private func sync() {
        guard let accountID = apple.activeID, apple.active != nil, !syncing else { return }
        generation = UUID()
        let run = generation
        syncing = true
        invoices = []
        status = "正在读取当前账号…"
        request = Task {
            do {
                let result = try await apple.commercePurchaseHistory(
                    sinceYear: 2008, allowSessionRefresh: false, requireTerminalPage: true
                )
                guard !Task.isCancelled, generation == run, apple.activeID == accountID else { return }
                invoices = CommercePurchaseHistory.mergeLedgerInvoices(result.ledgerInvoices)
                let count = invoices.reduce(0) { $0 + $1.lines.count }
                status = result.complete ? (count == 0 ? "未返回可识别记录（字段映射待验）。" : "已同步 \(count) 条。") : "分页未完成：已读取 \(count) 条。"
            } catch {
                guard !Task.isCancelled, generation == run, apple.activeID == accountID else { return }
                status = "读取失败，请检查登录状态或稍后重试。"
            }
            guard generation == run else { return }
            syncing = false
            request = nil
        }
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
