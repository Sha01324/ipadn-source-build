import SwiftUI
import UIKit

struct AppProductIDsSection: View {
    @EnvironmentObject private var store: ToolStore
    let appID: String
    let country: String
    let platform: AppPlatform
    @State private var products: [AppProductCatalog.Product] = []
    @State private var queryID: UUID?
    @State private var loading = false
    @State private var loaded = false
    @State private var issue: String?

    var body: some View {
        CardSection {
            Text("仅查询当前地区 App Store 公开展示的热门内购，不代表全部或非公开商品。")
                .font(.footnote).foregroundStyle(.secondary)
            if loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在获取产品 ID…").font(.subheadline)
                    Spacer()
                    Button("取消") { cancel() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail.productIDs.cancel")
                }
            } else if let issue {
                InlineIssue(message: issue, retry: start)
            } else if loaded && products.isEmpty {
                Text("当前地区没有查到公开的产品 ID，不代表此 App 没有内购。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("detail.productIDs.empty")
            } else if !loaded {
                Text("点击“获取”查询 \(country.uppercased()) 商店，无需登录。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(products) { product in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        if let name = product.name { Text(verbatim: name).font(.subheadline.weight(.medium)) }
                        Text(verbatim: product.id).font(.footnote.monospaced()).textSelection(.enabled)
                        if let price = product.price {
                            Text(verbatim: price).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Button { copy(product.id) } label: {
                        Image(systemName: "doc.on.doc").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(AppText.text("复制产品 ID \(product.id)"))
                    .accessibilityIdentifier("detail.productIDs.copy.\(product.id)")
                }
            }
            if !products.isEmpty {
                Button { copy(AppProductCatalog.copiedIDs(products)) } label: {
                    Label("复制全部 ID（\(products.count)）", systemImage: "doc.on.doc")
                        .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("detail.productIDs.copyAll")
            }
        } header: {
            HStack {
                Text("Product ID（产品 ID）").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                Spacer(minLength: 8)
                Button("获取", action: start).font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless).disabled(loading)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("获取产品 ID")
                    .accessibilityIdentifier("detail.productIDs.fetch")
            }
        }
        .accessibilityIdentifier("detail.productIDs")
        .task(id: queryID) {
            guard let currentID = queryID else { return }
            do {
                let result = try await AppProductCatalog.fetch(appID: appID, country: country, platform: platform)
                try Task.checkCancellation()
                guard queryID == currentID else { return }
                products = result
                loaded = true
                loading = false
            } catch {
                guard !Task.isCancelled, queryID == currentID else { return }
                loading = false
                if error is CancellationError { queryID = nil; return }
                issue = (error as? AppProductCatalog.CatalogError)?.localizedDescription
                    ?? AppText.text("无法连接产品目录，请检查网络后重试。")
            }
        }
        .onDisappear { cancel() }
    }

    private func start() {
        products = []
        issue = nil
        loaded = false
        loading = true
        queryID = UUID()
    }

    private func cancel() {
        queryID = nil
        loading = false
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        store.infoMessage = AppText.text("已复制到剪贴板")
        UX.feedback()
    }
}
