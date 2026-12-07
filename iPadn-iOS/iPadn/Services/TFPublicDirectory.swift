import Foundation
import libxml2
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A small public-directory adapter, not an Apple catalog or an availability guarantee.
enum TFPublicDirectory {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let iconURL: URL?
        let relativeTime: String?
        let categories: [String]
        let summary: String?
        var url: URL { URL(string: "https://departures.to/apps/" + id)! }
    }
    enum DirectoryError: Error, LocalizedError {
        case invalidResponse, tooLarge, http(Int)
        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "公开目录格式已变化或暂不可用，可尝试打开完整目录网页。"
            case .tooLarge: return "公开目录响应过大，已停止读取。"
            case .http(let status): return "公开目录返回错误（HTTP \(status)），请稍后重试。"
            }
        }
    }
    static let maximumBytes = 1024 * 1024

    // Separate from both Apple authentication and the public HTML session.
    private static let publicSession = makeSession()
    private static let imageSession = makeSession()

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: ResourceDelegate(), delegateQueue: nil)
    }

    static func isAllowedIconURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "img.departures.to",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.fragment == nil, parts.path.hasPrefix("/appicons/"),
              !parts.path.contains("\\"), !parts.path.split(separator: "/").contains("..") else { return false }
        return true
    }

    private static func isAllowedPageURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme == "https" && parts.host == "departures.to"
            && parts.user == nil && parts.password == nil && (parts.port == nil || parts.port == 443)
    }

    private final class ResourceDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let original = task.originalRequest?.url, let next = request.url else {
                completionHandler(nil)
                return
            }
            // Validate before following, not only after an off-site redirect has already been fetched.
            let allowed = isAllowedIconURL(original)
                ? isAllowedIconURL(next) : (isAllowedPageURL(next) && next.path == original.path)
            completionHandler(allowed ? request : nil)
        }

        #if canImport(Darwin)
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
        #endif
    }

    #if canImport(Darwin)
    static func fetch() async throws -> [Entry] {
        try parse(await fetchData(from: TFDirectoryPolicy.home, session: publicSession, image: false))
    }

    static func fetchIcon(from url: URL) async throws -> Data {
        try await fetchData(from: url, session: imageSession, image: true)
    }

    private static func fetchDescription(for entry: Entry) async throws -> String? {
        try parseDescription(await fetchData(from: entry.url, session: publicSession, image: false))
    }

    private static func fetchData(from url: URL, session: URLSession, image: Bool) async throws -> Data {
        guard image ? isAllowedIconURL(url) : isAllowedPageURL(url) else { throw DirectoryError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpShouldHandleCookies = false
        request.setValue(image ? "image/*" : "text/html", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, let finalURL = response.url,
              image ? isAllowedIconURL(finalURL) : (isAllowedPageURL(finalURL) && finalURL.path == url.path) else {
            throw DirectoryError.invalidResponse
        }
        guard response.statusCode == 200 else { throw DirectoryError.http(response.statusCode) }
        if image, response.mimeType?.hasPrefix("image/") != true { throw DirectoryError.invalidResponse }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw DirectoryError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumBytes else { throw DirectoryError.tooLarge }
            data.append(byte)
        }
        return data
    }

    static let details = DetailCache()

    actor DetailCache {
        private struct Cached {
            let summary: String?
            let expires: Date
        }
        private var cached: [String: Cached] = [:]
        private var pending: [String: Task<String?, Never>] = [:]

        func description(for entry: Entry) async -> String? {
            cached = cached.filter { $0.value.expires > Date() }
            if let value = cached[entry.id] { return value.summary }
            if let task = pending[entry.id] { return await task.value }
            // Coalesce concurrent sheets; cache missing/failed descriptions too, so reopening never retries in a loop.
            let task = Task { try? await TFPublicDirectory.fetchDescription(for: entry) }
            pending[entry.id] = task
            let summary = await task.value
            if cached.count >= 100 { cached.removeAll() }
            cached[entry.id] = Cached(summary: summary, expires: Date().addingTimeInterval(300))
            pending[entry.id] = nil
            return summary
        }
    }
    #endif

    static func parse(_ data: Data) throws -> [Entry] {
        let document = try readDocument(data)
        defer { xmlFreeDoc(document) }
        var component: xmlNodePtr?
        var ids: [String] = []
        try visit(xmlDocGetRootElement(document)) { node in
            guard let snapshot = attribute("wire:snapshot", of: node) else { return true }
            guard let root = (try? JSONSerialization.jsonObject(with: Data(snapshot.utf8))) as? [String: Any],
                  let memo = root["memo"] as? [String: Any], memo["name"] as? String == "status",
                  memo["path"] as? String == "apps",
                  let identity = memo["id"] as? String, attribute("wire:id", of: node) == identity,
                  let state = root["data"] as? [String: Any], state["status"] as? String == "open" else { return false }
            guard component == nil, let apps = state["apps"] as? [Any], apps.count == 2,
                  apps[0] is NSNull, let collection = apps[1] as? [String: Any],
                  collection["s"] as? String == "elcln", collection["modelClass"] as? String == "App\\Models\\App",
                  let keys = collection["keys"] as? [NSNumber] else { throw DirectoryError.invalidResponse }
            let allIDs = keys.map(\.stringValue)
            guard zip(keys, allIDs).allSatisfy({ number, id in
                String(cString: number.objCType) != "c" && !id.isEmpty && id.count <= 20 && id.utf8.allSatisfy({ (48...57).contains($0) })
            }), Set(allIDs).count == allIDs.count else { throw DirectoryError.invalidResponse }
            component = node
            ids = Array(allIDs.prefix(100))
            return false
        }
        guard let component else { throw DirectoryError.invalidResponse }
        // A recognized empty open component is a genuine empty result, not permission to scan elsewhere.
        if ids.isEmpty { return [] }
        let expected = Set(ids)
        var cards: [String: Entry] = [:]
        try visit(component.pointee.children) { node in
            // Never borrow cards from another Livewire component, even one nested under this root.
            guard attribute("wire:snapshot", of: node) == nil else { return false }
            guard tag(node) == "a", let href = attribute("href", of: node) else { return true }
            let prefix = "https://departures.to/apps/"
            guard href.hasPrefix(prefix) else { return false }
            let id = String(href.dropFirst(prefix.count))
            guard expected.contains(id), cards[id] == nil else { return false }
            var heading: xmlNodePtr?
            var summary: xmlNodePtr?
            var iconURL: URL?
            var categories: [String] = []
            try visit(node.pointee.children) { child in
                guard attribute("wire:snapshot", of: child) == nil, tag(child) != "a" else { return false }
                if tag(child) == "h3", heading == nil { heading = child; return false }
                if tag(child) == "p", summary == nil { summary = child; return false }
                if tag(child) == "img", iconURL == nil,
                   let source = attribute("src", of: child), let url = URL(string: source), isAllowedIconURL(url) {
                    iconURL = url
                }
                if tag(child) == "span", hasClass("inline-flex", on: child), hasClass("bg-base-200", on: child) {
                    let category = try text(in: child.pointee.children)
                    if !category.isEmpty, category.count <= 100, categories.count < 12, !categories.contains(category) {
                        categories.append(category)
                    }
                    return false
                }
                return true
            }
            guard let heading else { return false }
            let name = try text(in: heading.pointee.children, skippingSpans: true)
            guard !name.isEmpty, name.count <= 300 else { return false }
            var relativeTime: String?
            try visit(heading.pointee.children) { child in
                guard attribute("wire:snapshot", of: child) == nil else { return false }
                if tag(child) == "span" {
                    let value = try text(in: child.pointee.children)
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·")))
                    if relativeTime == nil, !value.isEmpty, value.count <= 80 { relativeTime = value }
                    return false
                }
                return true
            }
            let description = try summary.map { try text(in: $0.pointee.children) } ?? ""
            cards[id] = Entry(id: id, name: name, iconURL: iconURL, relativeTime: relativeTime,
                              categories: categories, summary: description.isEmpty ? nil : String(description.prefix(240)))
            return false
        }
        guard cards.count == ids.count else { throw DirectoryError.invalidResponse }
        return ids.compactMap { cards[$0] }
    }

    /// Only the visible description in the main app content; never related cards, metadata, or Livewire state.
    static func parseDescription(_ data: Data) throws -> String? {
        let document = try readDocument(data)
        defer { xmlFreeDoc(document) }
        var main: xmlNodePtr?
        try visit(xmlDocGetRootElement(document)) { node in
            guard attribute("wire:snapshot", of: node) == nil else { return false }
            if tag(node) == "main", main == nil { main = node; return false }
            return true
        }
        guard let main else { throw DirectoryError.invalidResponse }
        var summary: String?
        try visit(main.pointee.children) { node in
            guard attribute("wire:snapshot", of: node) == nil, tag(node) != "a" else { return false }
            if tag(node) == "p", hasClass("whitespace-pre-wrap", on: node) {
                let value = try text(in: node.pointee.children)
                if summary == nil, !value.isEmpty { summary = String(value.prefix(12000)) }
                return false
            }
            return true
        }
        return summary
    }

    private static func readDocument(_ data: Data) throws -> htmlDocPtr {
        guard data.count <= maximumBytes else { throw DirectoryError.tooLarge }
        guard let html = String(data: data, encoding: .utf8), !html.utf8.contains(0) else {
            throw DirectoryError.invalidResponse
        }
        // Real DOM ancestry, without loading external resources.
        let options = Int32(HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue)
        guard let document = html.withCString({ htmlReadMemory($0, Int32(html.utf8.count), nil, "UTF-8", options) }) else {
            throw DirectoryError.invalidResponse
        }
        return document
    }

    private static func hasClass(_ value: String, on node: xmlNodePtr) -> Bool {
        (attribute("class", of: node) ?? "").split(whereSeparator: \.isWhitespace).contains(Substring(value))
    }

    private static func tag(_ node: xmlNodePtr) -> String {
        node.pointee.name.map { String(cString: $0) } ?? ""
    }

    private static func attribute(_ name: String, of node: xmlNodePtr) -> String? {
        let value = name.withCString { xmlGetProp(node, UnsafeRawPointer($0).assumingMemoryBound(to: xmlChar.self)) }
        guard let value else { return nil }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    // Tree walking and text extraction deliberately share the same visibility exclusions.
    private static func visit(_ first: xmlNodePtr?, depth: Int = 0,
                              _ body: (xmlNodePtr) throws -> Bool) throws {
        guard depth < 128 else { throw DirectoryError.invalidResponse }
        var current = first
        while let node = current {
            if node.pointee.type == XML_ELEMENT_NODE, !isHidden(node), try body(node) {
                try visit(node.pointee.children, depth: depth + 1, body)
            }
            current = node.pointee.next
        }
    }

    private static func isHidden(_ node: xmlNodePtr) -> Bool {
        if ["head", "script", "style", "template", "noscript", "iframe", "object"].contains(tag(node)) { return true }
        if attribute("hidden", of: node) != nil || attribute("aria-hidden", of: node)?.lowercased() == "true" { return true }
        let classes = (attribute("class", of: node) ?? "").split(whereSeparator: \.isWhitespace)
        if classes.contains("hidden") || classes.contains("invisible") || classes.contains("sr-only") { return true }
        let style = (attribute("style", of: node) ?? "").lowercased().filter { !$0.isWhitespace }
        return style.split(separator: ";").contains { declaration in
            ["display:none", "visibility:hidden", "visibility:collapse"].contains(String(declaration).replacingOccurrences(of: "!important", with: ""))
        }
    }

    private static func text(in first: xmlNodePtr?, skippingSpans: Bool = false, depth: Int = 0) throws -> String {
        guard depth < 128 else { throw DirectoryError.invalidResponse }
        var parts: [String] = []
        var current = first
        while let node = current {
            if node.pointee.type == XML_TEXT_NODE, let content = node.pointee.content {
                parts.append(String(cString: content))
            } else if node.pointee.type == XML_ELEMENT_NODE, !isHidden(node),
                      attribute("wire:snapshot", of: node) == nil, !(skippingSpans && tag(node) == "span") {
                parts.append(try text(in: node.pointee.children, skippingSpans: skippingSpans, depth: depth + 1))
            }
            current = node.pointee.next
        }
        return parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
