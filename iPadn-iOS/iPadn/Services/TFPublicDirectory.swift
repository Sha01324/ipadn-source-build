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
        let summary: String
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

    private static let publicSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    #if canImport(Darwin)
    static func fetch() async throws -> [Entry] {
        var request = URLRequest(url: TFDirectoryPolicy.home, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await publicSession.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
              let finalURL = response.url, TFDirectoryPolicy.destination(for: finalURL) == .directory else {
            throw DirectoryError.invalidResponse
        }
        guard response.statusCode == 200 else { throw DirectoryError.http(response.statusCode) }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw DirectoryError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumBytes else { throw DirectoryError.tooLarge }
            data.append(byte)
        }
        return try parse(data)
    }
    #endif

    static func parse(_ data: Data) throws -> [Entry] {
        guard data.count <= maximumBytes else { throw DirectoryError.tooLarge }
        guard let html = String(data: data, encoding: .utf8), !html.utf8.contains(0) else {
            throw DirectoryError.invalidResponse
        }
        // Real HTML parsing, not a regex approximation of DOM ancestry. Never load external resources.
        let options = Int32(HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue)
        guard let document = html.withCString({ htmlReadMemory($0, Int32(html.utf8.count), nil, "UTF-8", options) }) else {
            throw DirectoryError.invalidResponse
        }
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
            try visit(node.pointee.children) { child in
                guard attribute("wire:snapshot", of: child) == nil, tag(child) != "a" else { return false }
                if tag(child) == "h3", heading == nil { heading = child }
                if tag(child) == "p", summary == nil { summary = child }
                return true
            }
            guard let heading else { return false }
            let name = try text(in: heading.pointee.children, skippingSpans: true)
            guard !name.isEmpty, name.count <= 300 else { return false }
            let description = try summary.map { try text(in: $0.pointee.children) } ?? ""
            cards[id] = Entry(id: id, name: name, summary: String(description.prefix(240)))
            return false
        }
        guard cards.count == ids.count else { throw DirectoryError.invalidResponse }
        return ids.compactMap { cards[$0] }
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
