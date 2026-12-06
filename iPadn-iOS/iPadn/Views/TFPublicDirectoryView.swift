import SwiftUI

/// Native iPadn presentation; the external site is available only as a labeled detail page.
struct TFDiscoverView: View {
    @State private var entries: [TFPublicDirectory.Entry] = []
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var lastLoaded: Date?

    private var visibleEntries: [TFPublicDirectory.Entry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.summary.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    TFDirectorySourceView()
                } label: {
                    Label("浏览完整目录与搜索", systemImage: "globe")
                }
                Text("来源为 Departures 第三方公开目录。以下是站点首屏标记可加入的条目，不是全部测试；名额与状态以 Apple 最终返回为准。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if isLoading {
                Section { ProgressView("正在获取公开测试…") }
            }
            if let errorMessage {
                Section {
                    InlineIssue(message: errorMessage) { Task { await load() } }
                }
            }
            if !visibleEntries.isEmpty {
                Section("公开测试") {
                    ForEach(visibleEntries) { entry in
                        NavigationLink {
                            TFDirectorySourceView(url: entry.url, title: entry.name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "app")
                                    .font(.title2).foregroundStyle(.tint)
                                    .frame(width: 40, height: 40)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: entry.name).font(.headline)
                                    if !entry.summary.isEmpty {
                                        Text(verbatim: entry.summary)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            } else if !isLoading && errorMessage == nil {
                Section {
                    Text(searchText.isEmpty ? "暂时没有可展示的公开条目，请刷新或浏览完整目录。" : "当前公开列表没有匹配项，可在完整目录网页继续搜索。")
                        .foregroundStyle(.secondary)
                }
            }
            if let lastLoaded {
                Section {
                    HStack {
                        Text("上次加载")
                        Spacer()
                        Text(lastLoaded, style: .time)
                    }.font(.caption).foregroundStyle(.secondary)
                    Text("目录浏览不需要登录。点选邀请后仍需使用当前 TestFlight 账号明确确认；不会自动加入、下载或安装。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .toolPage()
        .navigationTitle("可加入的 TestFlight")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索当前公开列表")
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(isLoading).accessibilityLabel("刷新公开测试")
            }
        }
        .task { if entries.isEmpty { await load() } }
    }

    @MainActor
    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let result = try await TFPublicDirectory.fetch()
            try Task.checkCancellation()
            entries = result
            lastLoaded = Date()
        } catch {
            guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
            errorMessage = (error as? TFPublicDirectory.DirectoryError)?.errorDescription
                ?? "无法加载公开测试目录，请检查网络后重试。已有列表仅供参考。"
        }
    }
}
