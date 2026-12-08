import SwiftUI
import WebKit
import UniformTypeIdentifiers

@MainActor
private final class PurchaseLedgerMessageProxy: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    weak var owner: PurchaseLedgerBrowser?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler(owner?.authorize(message) ?? false, nil)
    }
}

/// Ephemeral, independent web source. No AppleAccount, DSID, cookie or XSRF is read by native code.
@MainActor
private final class PurchaseLedgerBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var accumulator = PurchaseLedgerAccumulator()
    @Published var status = "尚未同步。导入与网页同步是独立来源，不代表全账号全部历史。"
    @Published var ready = false
    @Published var running = false
    @Published var confirmed = false
    @Published var sourceLabel = ""
    @Published var lastUpdated: Date?
    @Published var isImport = false
    private var documentID: String?
    private var runID: String?
    private var generation = UUID()
    private var pageLoaded = false
    private var authorizationUsed = false
    private var allowBlankReset = false
    @Published private(set) var rulesReady = false
    private let proxy = PurchaseLedgerMessageProxy()
    let webView: WKWebView

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(WKUserScript(source: PurchaseLedgerWebScript.observer, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        proxy.owner = self
        configuration.userContentController.add(proxy, name: "purchaseLedger")
        configuration.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: "purchaseLedgerAuthorization")
        webView.navigationDelegate = self
        status = "正在准备网页请求安全规则；规则就绪前不会打开页面。"
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ipadn-purchase-ledger-readonly-v1", encodedContentRuleList: PurchaseLedgerContentRules.encoded) { [weak self] list, error in
            guard let self else { return }
            guard error == nil, let list else {
                self.rulesReady = false
                self.status = "网页请求安全规则无法加载；已禁止连接和同步，可使用 JSON 导入。"
                return
            }
            self.webView.configuration.userContentController.add(list)
            self.rulesReady = true
            self.status = "网页请求安全规则已就绪；请主动连接并核对账号。"
        }
    }
    var hasLabel: Bool { !sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && sourceLabel.utf8.count <= 128 }
    private func isRAP(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "reportaproblem.apple.com" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }
    private func trusted(_ message: WKScriptMessage) -> Bool {
        message.frameInfo.isMainFrame && message.frameInfo.securityOrigin.protocol == "https" &&
        message.frameInfo.securityOrigin.host == "reportaproblem.apple.com" &&
        [0, 443].contains(message.frameInfo.securityOrigin.port) && isRAP(webView.url)
    }
    func authorize(_ message: WKScriptMessage) -> Bool {
        guard rulesReady, pageLoaded, ready, running, confirmed, hasLabel, !authorizationUsed,
              trusted(message), let body = message.body as? [String: Any],
              let doc = body["documentID"] as? String, doc == documentID,
              let id = body["runID"] as? String, id == runID,
              let epoch = body["generationID"] as? String, epoch == generation.uuidString else { return false }
        authorizationUsed = true // A page-world replay cannot start or cancel another run.
        return true
    }
    func connect() {
        guard rulesReady else { return }
        clear()
        webView.load(URLRequest(url: URL(string: "https://reportaproblem.apple.com/")!))
    }
    func reload() {
        guard rulesReady, !running else { return }
        webView.reload()
    }
    func closePage() {
        webView.stopLoading()
        allowBlankReset = true // Only this native teardown may navigate the main frame to blank.
        webView.loadHTMLString("", baseURL: nil)
    }
    func clear() {
        generation = UUID(); pageLoaded = false
        cancel()
        accumulator = PurchaseLedgerAccumulator(); lastUpdated = nil
        confirmed = false; ready = false; documentID = nil; isImport = false
        status = "新独立会话；请在 Apple 官方页面登录并核对授权账号。"
    }
    func cancel() {
        let wasRunning = running
        runID = nil; running = false; authorizationUsed = false
        webView.evaluateJavaScript("window.__ipadnPurchaseLedger?.cancel()", completionHandler: nil)
        if wasRunning { status = "已取消，保留的已接收记录不完整。" }
    }
    func sync() {
        guard rulesReady, pageLoaded, ready, confirmed, hasLabel, !running else { return }
        accumulator = PurchaseLedgerAccumulator(); isImport = false; lastUpdated = nil
        let id = UUID().uuidString
        let epoch = generation.uuidString
        authorizationUsed = false
        runID = id; running = true; status = "正在读取当前网页授权范围；尚未见末批。"
        // Only native UUIDs are interpolated. WebKit must obtain a one-use native reply before fetching.
        webView.evaluateJavaScript("(() => { if (!window.__ipadnPurchaseLedger) return false; void window.__ipadnPurchaseLedger.run('\(id)', '\(epoch)'); return true; })()") { [weak self] value, error in
            if (error != nil || (value as? Bool) != true), self?.runID == id { self?.fail() }
        }
    }
    private func fail() {
        cancel(); status = "网页同步未完成。可能缺少当次上下文、授权过期、分页异常或格式变化；可重新打开页面或导入 JSON。"
    }
    func receive(_ message: WKScriptMessage) {
        guard rulesReady, trusted(message),
              let body = message.body as? [String: Any],
              let kind = body["kind"] as? String,
              let doc = body["documentID"] as? String, doc.count <= 64 else { return }
        if kind == "ready" {
            guard pageLoaded, !running else { return }
            let epoch = generation
            webView.evaluateJavaScript("window.__ipadnPurchaseLedger?.documentID") { [weak self] value, _ in
                guard let self, self.generation == epoch, !self.running, (value as? String) == doc,
                      self.webView.url?.host == "reportaproblem.apple.com" else { return }
                if self.documentID != doc { self.confirmed = false }
                self.documentID = doc; self.ready = true
                if self.accumulator.pageCount == 0 { self.status = "已观察到 Apple 页面的购买记录请求；请核对网页账号、填写来源并确认后同步。" }
            }
            return
        }
        guard documentID == doc else { return }
        if kind == "changed" {
            clear(); status = "网页授权范围已变更。旧记录已清空，请重新核对账号后连接。"; return
        }
        guard running, let id = body["runID"] as? String, id == runID else { return }
        if kind == "failed" { fail(); return }
        guard kind == "batch", let batch = body["batch"] as? [String: Any] else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: batch)
            try accumulator.ingest(PurchaseLedgerParser.parse(data))
            lastUpdated = Date()
            if accumulator.reachedEnd {
                running = false; runID = nil
                status = "已见此来源末批（\(accumulator.pageCount) 批）。不代表账号所有历史或当前订阅权益。"
            } else { status = "已接收 \(accumulator.pageCount) 批；尚未见末批，记录不完整。" }
        } catch { fail() }
    }
    func importFile(_ url: URL) {
        guard confirmed, hasLabel else { return }
        cancel()
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PurchaseLedgerParser.maxBytes else { throw PurchaseLedgerError.limit }
            let batch = try PurchaseLedgerParser.parse(Data(contentsOf: url))
            var next = PurchaseLedgerAccumulator(); try next.ingest(batch)
            accumulator = next; lastUpdated = Date(); isImport = true
            status = "已导入一个 RAP JSON 批次；仅代表文件内容，不宣称完整，也不是网页同步。"
        } catch { status = "导入失败：仅支持不超过 8 MB、含 purchases 和 nextBatchId 的 RAP 购买记录 JSON。原文件未保存，旧记录未改动。" }
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // A document change can also mean an account switch. Never mix prior records.
        clear()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = rulesReady && isRAP(webView.url)
        if pageLoaded { webView.evaluateJavaScript("window.__ipadnPurchaseLedger?.announce()", completionHandler: nil) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        cancel(); ready = false; status = "Apple 页面未能打开。请稍后重试；不会绕过登录挑战。"
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard rulesReady, action.targetFrame?.isMainFrame == true else { decisionHandler(.cancel); return }
        if action.request.url?.absoluteString == "about:blank", allowBlankReset {
            allowBlankReset = false; decisionHandler(.allow); return
        }
        guard let url = action.request.url, url.scheme == "https", (url.port == nil || url.port == 443),
              url.user == nil, url.password == nil, let host = url.host,
              ["reportaproblem.apple.com", "idmsa.apple.com", "appleid.apple.com", "account.apple.com"].contains(host) else { decisionHandler(.cancel); return }
        if host == "reportaproblem.apple.com" {
            let method = (action.request.httpMethod ?? "GET").uppercased()
            if !["GET", "HEAD"].contains(method) || !["/", "/__logged_in"].contains(url.path) { decisionHandler(.cancel); return }
        }
        decisionHandler(.allow)
    }
}

private struct PurchaseLedgerWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct PurchaseLedgerView: View {
    @StateObject private var ledger = PurchaseLedgerBrowser()
    @State private var showBrowser = false
    @State private var importing = false
    @State private var share: SharedFile?
    @State private var temporaryExport: URL?
    @State private var exportError = false

    var body: some View {
        List {
            Section {
                Text("当前独立授权媒体账号在 Apple 购买记录中可见的订单与内购／订阅历史。不是实时订阅权益，不保证全部历史、家庭成员或外部支付。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("来源备注（自行核对的账号，不要填密码）", text: $ledger.sourceLabel)
                    .autocorrectionDisabled().disabled(!ledger.accumulator.invoices.isEmpty || ledger.running)
                Toggle("我已核对网页／文件所属账号", isOn: $ledger.confirmed)
                    .disabled(ledger.running)
                Text("不关联 iPadn 当前商店账号。记录仅保留在此工具的内存中；离开后不落盘。换账号请先清空。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("实验性 · 独立 RAP 来源") }
            Section {
                Button("连接 Apple 官方购买记录", systemImage: "globe") { ledger.connect(); showBrowser = true }
                    .disabled(!ledger.rulesReady || ledger.running || !ledger.accumulator.invoices.isEmpty)
                Button("导入购买记录 JSON（不是同步）", systemImage: "square.and.arrow.down") { importing = true }
                    .disabled(!ledger.hasLabel || !ledger.confirmed || ledger.running || !ledger.accumulator.invoices.isEmpty)
                Text("JSON 格式：一个 RAP API 批次，顶层 purchases 数组和字符串 nextBatchId。只读入最小账单字段；不要导入 Cookie、cURL、密码或账号会话文件。")
                    .font(.caption).foregroundStyle(.secondary)
                if ledger.running { Button("取消同步", role: .cancel) { ledger.cancel() } }
                Text(ledger.status).font(.footnote)
                if let date = ledger.lastUpdated { Text("最近接收：\(date.formatted())").font(.caption).foregroundStyle(.secondary) }
                Button("主动分享 CSV", systemImage: "square.and.arrow.up") { export() }
                    .disabled(ledger.accumulator.invoices.isEmpty || ledger.running)
                Button("清空记录与网页会话", role: .destructive) {
                    ledger.clear(); ledger.sourceLabel = ""
                    ledger.webView.stopLoading()
                    ledger.webView.configuration.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
                    ledger.closePage()
                    cleanExport()
                }
            } header: { Text(ledger.isImport ? "本地文件导入" : "前台只读同步") }
            ForEach(ledger.accumulator.invoices) { invoice in
                Section {
                    if let total = invoice.amount { Text("订单总额原文：\(total)").font(.footnote) }
                    if invoice.pending == true { Text("待处理：不代表已扣款").foregroundStyle(.orange) }
                    ForEach(invoice.lines) { line in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack { Text(line.name); Spacer(); Text(line.amount ?? "金额未知").monospacedDigit() }
                            Text([line.kind, line.mediaType, line.date].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            if let description = line.subscription { Text("订阅历史：\(description)").font(.caption) }
                            if line.isCredit == true { Text("Credit／退款相关记录（不推断进度）").font(.caption).foregroundStyle(.orange) }
                        }
                    }
                } header: { Text([invoice.order ?? invoice.id, invoice.date].compactMap { $0 }.joined(separator: " · ")) }
            }
        }
        .navigationTitle("内购与订阅账单（实验性）")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showBrowser, onDismiss: { ledger.cancel() }) {
            NavigationStack {
                VStack(spacing: 8) {
                    Text("仅在 Apple 页面登录，核对显示的账号；不使用 iPadn 商店凭据。若登录受限，请停止，不绕过挑战。")
                        .font(.caption).padding(.horizontal)
                    PurchaseLedgerWebView(webView: ledger.webView)
                    TextField("已核对账号的来源备注", text: $ledger.sourceLabel).textFieldStyle(.roundedBorder)
                        .disabled(ledger.running || !ledger.accumulator.invoices.isEmpty).padding(.horizontal)
                    Toggle("我确认当前网页授权账号", isOn: $ledger.confirmed).disabled(!ledger.ready || ledger.running).padding(.horizontal)
                    Text(ledger.status).font(.caption).padding(.horizontal)
                    HStack {
                        Button("重新加载页面") { ledger.reload() }.disabled(!ledger.rulesReady || ledger.running)
                        Spacer()
                        if ledger.running { Button("取消") { ledger.cancel() } }
                        else { Button("同步") { ledger.sync() }.disabled(!ledger.ready || !ledger.confirmed || !ledger.hasLabel) }
                    }.padding()
                }
                .navigationTitle("Apple 官方购买记录")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showBrowser = false } } }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { ledger.importFile(url) }
        }
        .sheet(item: $share, onDismiss: cleanExport) { file in ShareSheet(items: [file.url]) }
        .alert("导出失败", isPresented: $exportError) { Button("好", role: .cancel) {} } message: { Text("无法创建受保护的临时文件。") }
        .onDisappear { ledger.cancel(); if !showBrowser && share == nil { cleanExport() } }
    }
    private func export() {
        cleanExport()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("purchase-ledger-\(UUID().uuidString).csv")
        do {
            try PurchaseLedgerCSV.make(ledger.accumulator.invoices, source: ledger.sourceLabel).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            temporaryExport = url; share = SharedFile(url: url)
        } catch { exportError = true }
    }
    private func cleanExport() {
        if let url = temporaryExport { try? FileManager.default.removeItem(at: url) }
        temporaryExport = nil
    }
}
