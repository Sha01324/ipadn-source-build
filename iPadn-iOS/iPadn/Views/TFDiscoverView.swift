import SwiftUI
import WebKit
import Combine

/// The directory has its own ephemeral WebKit store, never the Apple authentication jar.
struct TFDirectorySourceView: View {
    @StateObject private var browser: TFDirectoryBrowser
    private let title: String

    init(url: URL = TFDirectoryPolicy.home, title: String = "公开目录网页") {
        _browser = StateObject(wrappedValue: TFDirectoryBrowser(initialURL: url))
        self.title = title
    }
    @ObservedObject private var account = TFHomeModel.shared
    @State private var confirmation = TFInvitationConfirmation()
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("来源：Departures 第三方公开目录")
                    .font(.caption.weight(.semibold))
                Text("可浏览和搜索公开测试；名额与开放状态以 Apple 最终返回为准。浏览不会自动加入，也不会向目录传入 Apple 账号凭据。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal).padding(.vertical, 8)
            if browser.isLoading { ProgressView().frame(maxWidth: .infinity).padding(4) }
            if let message = notice ?? browser.errorMessage {
                HStack(alignment: .top) {
                    Text(verbatim: message).font(.footnote)
                    Spacer()
                    Button("关闭") { notice = nil; browser.errorMessage = nil }
                }
                .padding(10).background(Color.secondary.opacity(0.1))
            }
            if account.isJoiningInvitation {
                ProgressView("正在加入测试…").padding(8)
            }
            if let result = account.invitationMessage {
                Text(verbatim: result).font(.footnote).padding(8)
            }
            TFDirectoryWebView(browser: browser)
        }
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { browser.back() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canGoBack).accessibilityLabel("返回上一页")
                Button { browser.forward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!browser.canGoForward).accessibilityLabel("前往下一页")
                Spacer()
                Button { browser.home() } label: { Image(systemName: "house") }
                    .accessibilityLabel("返回公开测试目录")
                Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("重新加载目录")
            }
        }
        .onReceive(browser.invitations) { invitation in
            guard account.isSignedIn else {
                notice = "请返回 TestFlight 页面连接账号，再点选公开测试。"
                return
            }
            guard !account.isJoiningInvitation else {
                notice = "正在处理上一次加入请求，请先等待结果。"
                return
            }
            confirmation.offer(invitation, accountIdentifier: AppleAccount.normalizedIdentifier(account.email))
        }
        .actionConfirmation(
            isPresented: Binding(get: { confirmation.pending != nil }, set: { if !$0 { confirmation.cancel() } }),
            title: "确认加入此 TestFlight 测试？",
            message: "目标：\(confirmation.pending?.invitation.url.absoluteString ?? "")\n将使用当前已连接账号 \(TFHomeModel.mask(confirmation.pending?.accountIdentifier ?? account.email)) 加入此测试。此操作会更改账号的测试项目，不会自动下载或安装。",
            confirmTitle: "确认加入测试"
        ) {
            guard confirmation.pending != nil else { return }
            guard let invitation = confirmation.confirm(
                accountIdentifier: AppleAccount.normalizedIdentifier(account.email), isSignedIn: account.isSignedIn
            ) else {
                notice = "账号已变更，请重新选择测试并确认。"
                return
            }
            account.acceptInvitation(invitation)
        }
        .onChange(of: account.email) { _ in confirmation.cancel() }
        .onChange(of: account.isSignedIn) { _ in confirmation.cancel() }
        .onDisappear { confirmation.cancel() }
    }
}

@MainActor
private final class TFDirectoryBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var errorMessage: String?
    let invitations = PassthroughSubject<TFInvitation, Never>()
    let webView: WKWebView

    init(initialURL: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        load(initialURL)
    }

    func home() { load(TFDirectoryPolicy.home) }
    func reload() {
        errorMessage = nil
        if let url = webView.url, TFDirectoryPolicy.destination(for: url) == .directory {
            load(url)
        } else { home() }
    }
    func back() { webView.goBack() }
    func forward() { webView.goForward() }

    private func load(_ url: URL) {
        errorMessage = nil
        isLoading = true
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    private func route(_ url: URL) -> Bool {
        switch TFDirectoryPolicy.destination(for: url) {
        case .directory: return true
        case .invitation(let value): invitations.send(value)
        case .blocked: errorMessage = "该跳转不是目录站内页面或有效的 Apple TestFlight 公开邀请，已阻止打开。"
        }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        decisionHandler(route(url) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, route(url) { load(url) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        errorMessage = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish()
        errorMessage = "目录网页进程已退出，请重新加载。"
    }
    private func fail(_ error: Error) {
        finish()
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        errorMessage = "无法加载公开测试目录，请检查网络后重试。"
    }
    private func finish() {
        isLoading = false
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }
}

private struct TFDirectoryWebView: UIViewRepresentable {
    let browser: TFDirectoryBrowser
    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    static func dismantleUIView(_ webView: WKWebView, coordinator: ()) {
        webView.stopLoading()
    }
}
