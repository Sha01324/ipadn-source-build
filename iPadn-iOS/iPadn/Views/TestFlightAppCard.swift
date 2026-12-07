import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Keeps the existing TestFlight icon/status/actions supplied by the row. Public
/// metadata is decoration: an absent listing never disables a TestFlight action.
struct TestFlightAppCard<Icon: View, Status: View, Accessory: View>: View {
    let name: String
    let developer: String
    let bundleID: String
    let country: String
    let showsScreenshots: Bool
    let icon: Icon
    let status: Status
    let accessory: Accessory
    @State private var metadata: AppStoreMetadata?
    @State private var loadedKey: String?
    @ScaledMetric(relativeTo: .subheadline) private var metadataHeight: CGFloat = 76

    init(name: String, developer: String, bundleID: String, country: String, showsScreenshots: Bool,
         @ViewBuilder icon: () -> Icon, @ViewBuilder status: () -> Status,
         @ViewBuilder accessory: () -> Accessory) {
        self.name = name
        self.developer = developer
        self.bundleID = bundleID
        self.country = country
        self.showsScreenshots = showsScreenshots
        self.icon = icon()
        self.status = status()
        self.accessory = accessory()
    }

    private var lookupKey: String { "\(country.lowercased())|\(bundleID.lowercased())" }
    private var displayName: String { metadata?.trackName ?? name }
    private var displayDeveloper: String { metadata?.developerName ?? developer }
    private var rating: Double? { metadata?.averageUserRating.flatMap { $0 > 0 ? $0 : nil } }
    private var ratingText: String { String(format: "%.1f", rating ?? 0) }
    private var spokenLabel: String {
        var parts = [displayName, displayDeveloper]
        if rating != nil { parts.append(AppText.text("评分 \(ratingText)，满分 5 分，\(metadata?.userRatingCount ?? 0) 条评价")) }
        return parts.filter { !$0.isEmpty }.joined(separator: "，")
    }

    private var screenshots: [URL] {
        guard showsScreenshots, let metadata else { return [] }
        #if canImport(UIKit)
        if UIDevice.current.userInterfaceIdiom == .pad, !metadata.ipadScreenshotUrls.isEmpty {
            return Array(metadata.ipadScreenshotUrls.prefix(4))
        }
        #endif
        let urls = metadata.screenshotUrls.isEmpty ? metadata.ipadScreenshotUrls : metadata.screenshotUrls
        return Array(urls.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                artwork
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: (metadata?.primaryGenreName ?? "TestFlight").uppercased())
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(verbatim: displayName)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: displayDeveloper)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let rating {
                        HStack(spacing: 4) {
                            HStack(spacing: 1) {
                                ForEach(0..<5) { index in
                                    Image(systemName: starSymbol(index: index, rating: rating))
                                }
                            }
                            Text(verbatim: ratingText)
                            Text("· \(metadata?.userRatingCount ?? 0)")
                                .lineLimit(1)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: metadataHeight, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: spokenLabel))
                accessory
                    .fixedSize(horizontal: true, vertical: false)
            }
            status
                .padding(.leading, 74)
            if !screenshots.isEmpty {
                TestFlightScreenshotStrip(urls: screenshots)
                    .id(screenshots)
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .task(id: lookupKey) {
            guard loadedKey != lookupKey else { return }
            metadata = nil
            let result = await AppStoreMetadataService.shared.lookup(bundleID: bundleID, country: country)
            guard !Task.isCancelled else { return }
            metadata = result
            loadedKey = lookupKey
        }
    }

    private var artwork: some View {
        AsyncImage(url: metadata?.artworkURL, transaction: Transaction(animation: nil)) { phase in
            if case let .success(image) = phase {
                image.resizable().scaledToFill()
            } else {
                icon
            }
        }
        .frame(width: 60, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private func starSymbol(index: Int, rating: Double) -> String {
        let rounded = (rating * 2).rounded() / 2
        if rounded >= Double(index + 1) { return "star.fill" }
        if rounded >= Double(index) + 0.5 { return "star.leadinghalf.filled" }
        return "star"
    }
}

/// Preload every selected image before revealing the fixed-height strip. A bad image
/// suppresses the whole strip, rather than leaving broken tiles or resizing each tile.
private struct TestFlightScreenshotStrip: View {
    let urls: [URL]
    @State private var loaded: [URL: Image] = [:]
    @State private var failed = false
    private var ready: Bool { !failed && urls.allSatisfy { loaded[$0] != nil } }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if ready {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                            if let image = loaded[url] {
                                image.resizable().scaledToFit()
                                    .frame(height: 132)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }
                .frame(height: 132)
            } else if !failed {
                // These loaders all mount immediately, not only when scrolled into view.
                HStack(spacing: 0) {
                    ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                        AsyncImage(url: url, transaction: Transaction(animation: nil)) { phase in
                            switch phase {
                            case .success, .failure:
                                Color.clear.onAppear { record(phase, url: url) }
                            default:
                                Color.clear
                            }
                        }
                        .frame(width: 1, height: 1)
                    }
                }
                .hidden()
                .frame(height: 0)
                .clipped()
            }
        }
        .frame(height: ready ? 132 : 0)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
    }

    private func record(_ phase: AsyncImagePhase, url: URL) {
        switch phase {
        case let .success(image): loaded[url] = image
        case .failure: failed = true; loaded = [:]
        default: break
        }
    }
}
