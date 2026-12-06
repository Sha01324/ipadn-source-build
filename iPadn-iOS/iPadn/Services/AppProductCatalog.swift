import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Apple's public top-in-app-purchasables view, not a complete product inventory.
enum AppProductCatalog {
    struct Product: Identifiable, Equatable, Sendable {
        let id: String
        let name: String?
        let price: String?
    }

    enum CatalogError: Error, LocalizedError, Equatable {
        case invalidRequest, invalidResponse, unavailable, rateLimited, http(Int)

        var errorDescription: String? {
            switch self {
            case .invalidRequest: return AppText.text("App ID 或商店地区无效。")
            case .invalidResponse: return AppText.text("无法解析产品目录，请稍后重试。")
            case .unavailable: return AppText.text("此 App 在当前地区没有可用的公开产品目录（404）。")
            case .rateLimited: return AppText.text("Apple 请求限流（429），请稍后重试。")
            case .http(let status): return AppText.text("获取产品目录失败（HTTP \(status)）。")
            }
        }
    }

    // This public lookup must not send account cookies or stored credentials.
    private static let publicSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    static func request(appID: String, country: String, platform: AppPlatform) throws -> URLRequest {
        guard !appID.isEmpty, appID.utf8.allSatisfy({ (48...57).contains($0) }),
              UInt64(appID).map({ $0 > 0 }) == true else { throw CatalogError.invalidRequest }
        let region = country.lowercased()
        guard region.utf8.count == 2, region.utf8.allSatisfy({ (97...122).contains($0) }) else {
            throw CatalogError.invalidRequest
        }
        let family: String
        switch platform {
        case .iOS: family = "iphone"
        case .iPadOS: family = "ipad"
        case .macOS: family = "mac"
        case .tvOS: family = "appletv"
        }
        let language = region == "cn" ? "zh-Hans-CN" : (region == "jp" ? "ja" : "en-US")
        var components = URLComponents(string: "https://apps.apple.com/api/apps/v1/catalog/\(region)/apps/\(appID)")!
        components.queryItems = [URLQueryItem(name: "platform", value: family),
                                URLQueryItem(name: "views", value: "top-in-app-purchasables"),
                                URLQueryItem(name: "l", value: language)]
        guard let url = components.url else { throw CatalogError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("https://apps.apple.com/\(region)/app/id\(appID)", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func fetch(appID: String, country: String, platform: AppPlatform,
                      session: URLSession? = nil) async throws -> [Product] {
        try Task.checkCancellation()
        let request = try request(appID: appID, country: country, platform: platform)
        do {
            let (data, response) = try await (session ?? publicSession).data(for: request)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse else { throw CatalogError.invalidResponse }
            switch response.statusCode {
            case 200: return try parse(data, appID: appID)
            case 404: throw CatalogError.unavailable
            case 429: throw CatalogError.rateLimited
            default: throw CatalogError.http(response.statusCode)
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }

    static func parse(_ data: Data, appID: String) throws -> [Product] {
        guard data.count <= 5 * 1024 * 1024,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["errors"] == nil,
              let apps = root["data"] as? [[String: Any]], apps.count == 1,
              let app = apps.first, app["id"] as? String == appID, app["type"] as? String == "apps",
              app["attributes"] is [String: Any] else { throw CatalogError.invalidResponse }
        // An omitted view is normal for apps without public in-app purchases.
        guard let rawViews = app["views"] else { return [] }
        guard let views = rawViews as? [String: Any] else { throw CatalogError.invalidResponse }
        guard let rawView = views["top-in-app-purchasables"] else { return [] }
        guard let view = rawView as? [String: Any], let items = view["data"] as? [Any] else {
            throw CatalogError.invalidResponse
        }
        var seen = Set<String>()
        return items.compactMap { item in
            guard let item = item as? [String: Any], let attributes = item["attributes"] as? [String: Any],
                  let id = attributes["offerName"] as? String, validProductID(id), seen.insert(id).inserted else { return nil }
            let offers = attributes["offers"] as? [Any] ?? []
            let price = offers.compactMap { ($0 as? [String: Any])?["priceFormatted"] as? String }
                .compactMap(nonempty).first
            return Product(id: id, name: nonempty(attributes["name"] as? String), price: price)
        }
    }

    static func copiedIDs(_ products: [Product]) -> String {
        products.map(\.id).joined(separator: "\n")
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func validProductID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }
}
