import SwiftUI
import UIKit

/// Native iPadn list and details; the third-party web source is always an explicit secondary destination.
struct TFDiscoverView: View {
    @State private var entries: [TFPublicDirectory.Entry] = []
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var lastLoaded: Date?
    @State private var detailEntry: TFPublicDirectory.Entry?
    @State private var sourceEntry: TFPublicDirectory.Entry?

    private var visibleEntries: [TFPublicDirectory.Entry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.summary?.localizedCaseInsensitiveContains(query) ?? false)
                || $0.categories.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    TFDirectorySourceView()
                } label: {
                    Label("浏览完整目录与搜索", systemImage: "globe")
                }
                Text("来源：Departures 第三方公开目录")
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
                        HStack(alignment: .center, spacing: 12) {
                            Button { detailEntry = entry } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    TFDirectoryIcon(entry: entry)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(verbatim: entry.name)
                                            .font(.headline).foregroundStyle(.primary).lineLimit(2)
                                        if let time = entry.relativeTime {
                                            Text(verbatim: time).font(.caption2).foregroundStyle(.secondary)
                                        }
                                        TFDirectoryChips(categories: Array(entry.categories.prefix(2)))
                                        TFDirectoryRowSummary(entry: entry)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("查看应用简介与测试信息")
                            Button("加入") { sourceEntry = entry }
                                .buttonStyle(CapsuleButtonStyle())
                                .fixedSize()
                                .accessibilityLabel("加入 \(entry.name) 的测试")
                                .accessibilityHint("先打开邀请来源，仍需确认，不会自动加入")
                        }
                        .padding(.vertical, 6)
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
        .sheet(item: $detailEntry) { entry in
            NavigationStack { TFDirectoryDetailView(entry: entry) }
        }
        .navigationDestination(isPresented: Binding(
            get: { sourceEntry != nil }, set: { if !$0 { sourceEntry = nil } }
        )) {
            if let entry = sourceEntry { TFDirectorySourceView(url: entry.url, title: entry.name) }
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

/// SwiftUI.AsyncImage has no session injection. Keep its phase-based API, but never use its shared network session.
private struct TFDirectoryAsyncImage<Content: View>: View {
    let url: URL?
    let content: (AsyncImagePhase) -> Content
    @State private var phase: AsyncImagePhase = .empty

    init(url: URL?, @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.url = url
        self.content = content
    }

    var body: some View {
        content(phase)
            .task(id: url) {
                phase = .empty
                guard let url else { return }
                do {
                    let data = try await TFPublicDirectory.fetchIcon(from: url)
                    try Task.checkCancellation()
                    guard let image = UIImage(data: data) else { throw TFPublicDirectory.DirectoryError.invalidResponse }
                    phase = .success(Image(uiImage: image))
                } catch {
                    if !Task.isCancelled { phase = .failure(error) }
                }
            }
    }
}

private struct TFDirectoryIcon: View {
    let entry: TFPublicDirectory.Entry
    var size: CGFloat = 56
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        TFDirectoryAsyncImage(url: entry.iconURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.accentColor.opacity(0.12)
                    Text(verbatim: String(entry.name.prefix(1)))
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                    if entry.iconURL != nil, case .empty = phase {
                        ProgressView().scaleEffect(0.55).offset(x: size * 0.28, y: size * 0.28)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 12.75, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12.75, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1 / displayScale)
        }
        .accessibilityHidden(true)
    }
}

private struct TFDirectoryRowSummary: View {
    let entry: TFPublicDirectory.Entry
    @State private var loaded: String?

    private var text: String? { entry.summary ?? loaded }

    var body: some View {
        Group {
            if let text {
                Text(verbatim: text)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .task(id: entry.id) {
            guard entry.summary == nil else { return }
            loaded = await TFPublicDirectory.details.description(for: entry)
        }
    }
}

private struct TFDirectoryChips: View {
    let categories: [String]

    var body: some View {
        if !categories.isEmpty {
            HStack(spacing: 5) {
                ForEach(categories, id: \.self) { category in
                    Text(verbatim: category)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.09), in: Capsule())
                }
            }
        }
    }
}

private struct TFDirectoryDetailView: View {
    let entry: TFPublicDirectory.Entry
    @Environment(\.dismiss) private var dismiss
    @State private var description: String?
    @State private var isLoading = true

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    TFDirectoryIcon(entry: entry, size: 88)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: entry.name).font(.title3.weight(.semibold))
                        if let time = entry.relativeTime {
                            Text(verbatim: time).font(.caption2).foregroundStyle(.secondary)
                        }
                        Text("Departures 公开目录").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
                if !entry.categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        TFDirectoryChips(categories: entry.categories)
                    }
                }
            }
            Section("应用简介") {
                if let summary = description ?? entry.summary {
                    Text(verbatim: summary).font(.body).textSelection(.enabled)
                } else if !isLoading {
                    Text("目录暂未提供更多简介，可查看来源网页。")
                        .foregroundStyle(.secondary)
                }
                if isLoading { ProgressView("正在获取应用简介…").font(.caption) }
            }
            Section {
                Text("公开目录不代表 Apple 当前仍有名额。加入测试会先打开来源页面，点选邀请后仍须使用当前账号明确确认；不会自动加入、下载或安装。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .toolPage()
        .navigationTitle("测试详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                NavigationLink {
                    TFDirectorySourceView(url: entry.url, title: entry.name)
                } label: {
                    Text("加入测试").frame(maxWidth: .infinity)
                }
                .buttonStyle(CapsuleButtonStyle(filled: true))
                NavigationLink {
                    TFDirectorySourceView(url: entry.url, title: entry.name)
                } label: {
                    Label("在网页中查看", systemImage: "globe").font(.footnote)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding().background(.regularMaterial)
        }
        .task(id: entry.id) {
            isLoading = true
            let value = await TFPublicDirectory.details.description(for: entry)
            guard !Task.isCancelled else { return }
            description = value
            isLoading = false
        }
    }
}
