import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Public listing data only. Never shares a session, cookies or credentials with Apple sign-in.
struct AppStoreMetadata: Equatable, Sendable {
    let trackName: String?
    let sellerName: String?
    let artistName: String?
    let primaryGenreName: String?
    let averageUserRating: Double?
    let userRatingCount: Int?
    let artworkUrl512: URL?
    let artworkUrl100: URL?
    let screenshotUrls: [URL]
    let ipadScreenshotUrls: [URL]
    let trackViewUrl: URL?
    let trackId: Int64?

    var developerName: String? { sellerName ?? artistName }
    var artworkURL: URL? { artworkUrl512 ?? artworkUrl100 }
    static let bodyLimit = 2 * 1024 * 1024

    static func isLookupURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "itunes.apple.com"
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    static func imageURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              host.hasSuffix(".mzstatic.com") || host.hasSuffix(".apple.com") else { return nil }
        return url
    }

    static func lookupURL(bundleID: String, country: String) -> URL? {
        let bundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty, bundleID.utf8.count <= 255 else { return nil }
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [URLQueryItem(name: "bundleId", value: bundleID),
                                 URLQueryItem(name: "country", value: countryCode(country))]
        return components.url
    }

    static func countryCode(_ value: String) -> String {
        let code = value.lowercased()
        return code.utf8.count == 2 && code.utf8.allSatisfy { (97...122).contains($0) } ? code : "us"
    }

    static func parse(_ data: Data, response: HTTPURLResponse, bundleID: String) -> Self? {
        guard let url = response.url, isLookupURL(url), response.statusCode == 200,
              data.count <= bodyLimit,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let item = envelope.results.first(where: { $0.bundleId?.lowercased() == bundleID.lowercased() }) else { return nil }
        let rating = item.averageUserRating.flatMap { $0.isFinite && (0...5).contains($0) ? $0 : nil }
        // Product links now use apps.apple.com; they are data, never lookup endpoints.
        let productURL = item.trackViewUrl.flatMap(URL.init(string:)).flatMap { url -> URL? in
            guard url.scheme == "https", ["apps.apple.com", "itunes.apple.com"].contains(url.host?.lowercased() ?? ""),
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return nil }
            return url
        }
        return Self(trackName: item.trackName, sellerName: item.sellerName, artistName: item.artistName,
                    primaryGenreName: item.primaryGenreName, averageUserRating: rating,
                    userRatingCount: item.userRatingCount.flatMap { $0 >= 0 ? $0 : nil },
                    artworkUrl512: imageURL(item.artworkUrl512), artworkUrl100: imageURL(item.artworkUrl100),
                    screenshotUrls: (item.screenshotUrls ?? []).compactMap { imageURL($0) },
                    ipadScreenshotUrls: (item.ipadScreenshotUrls ?? []).compactMap { imageURL($0) },
                    trackViewUrl: productURL, trackId: item.trackId)
    }

    private struct Envelope: Decodable { let results: [Item] }
    private struct Item: Decodable {
        let bundleId: String?
        let trackName: String?
        let sellerName: String?
        let artistName: String?
        let primaryGenreName: String?
        let averageUserRating: Double?
        let userRatingCount: Int?
        let artworkUrl512: String?
        let artworkUrl100: String?
        let screenshotUrls: [String]?
        let ipadScreenshotUrls: [String]?
        let trackViewUrl: String?
        let trackId: Int64?
    }
}

/// Coalesces duplicate rows, including failures, for five minutes. Cancelling the last
/// visible consumer cancels queued/in-flight work; a cancelled request is not cached.
actor AppStoreMetadataService {
    static let shared = AppStoreMetadataService()
    typealias Fetch = @Sendable (URL) async throws -> (Data, HTTPURLResponse)
    private struct Cached { let value: AppStoreMetadata?; let expires: Date }
    private struct Pending {
        let token = UUID()
        let url: URL
        let bundleID: String
        var waiters: [UUID: CheckedContinuation<AppStoreMetadata?, Never>] = [:]
        var work: Task<Void, Never>?
    }
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private var cache: [String: Cached] = [:]
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var running = 0

    init(now: @escaping @Sendable () -> Date = { Date() },
         fetch: @escaping Fetch = { try await AppStoreLookupRequest().load($0) }) {
        self.now = now
        self.fetch = fetch
    }

    func lookup(bundleID: String, country: String) async -> AppStoreMetadata? {
        guard !Task.isCancelled, let url = AppStoreMetadata.lookupURL(bundleID: bundleID, country: country) else { return nil }
        let key = url.absoluteString.lowercased()
        if let hit = cache[key], hit.expires > now() { return hit.value }
        let consumer = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if pending[key] == nil {
                    pending[key] = Pending(url: url, bundleID: bundleID.trimmingCharacters(in: .whitespacesAndNewlines))
                    queue.append(key)
                }
                pending[key]?.waiters[consumer] = continuation
                startNext()
            }
        } onCancel: {
            Task { await self.cancel(key: key, consumer: consumer) }
        }
    }

    private func cancel(key: String, consumer: UUID) {
        guard var entry = pending[key], let waiter = entry.waiters.removeValue(forKey: consumer) else { return }
        waiter.resume(returning: nil)
        if entry.waiters.isEmpty {
            entry.work?.cancel()
            pending.removeValue(forKey: key)
            queue.removeAll { $0 == key }
        } else {
            pending[key] = entry
        }
    }

    private func startNext() {
        while running < 3, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let entry = pending[key] else { continue }
            running += 1
            let fetch = self.fetch
            pending[key]?.work = Task {
                var value: AppStoreMetadata?
                if !Task.isCancelled, let (data, response) = try? await fetch(entry.url), !Task.isCancelled {
                    value = AppStoreMetadata.parse(data, response: response, bundleID: entry.bundleID)
                }
                finish(key: key, token: entry.token, value: value, cancelled: Task.isCancelled)
            }
        }
    }

    private func finish(key: String, token: UUID, value: AppStoreMetadata?, cancelled: Bool) {
        running -= 1
        if let entry = pending[key], entry.token == token {
            pending.removeValue(forKey: key)
            if !cancelled {
                let date = now()
                cache = cache.filter { $0.value.expires > date }
                if cache.count >= 256, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
                    cache.removeValue(forKey: oldest)
                }
                cache[key] = Cached(value: value, expires: date.addingTimeInterval(300))
            }
            for waiter in entry.waiters.values { waiter.resume(returning: value) }
        }
        startNext()
    }
}

/// A bounded streaming transfer: data(for:) would allocate the entire response before
/// checking its size. A delegate also prevents redirect/authentication credential leaks.
final class AppStoreLookupRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Output = (Data, HTTPURLResponse)
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Output, Error>?
    private var result: Result<Output, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var data = Data()

    func load(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        guard AppStoreMetadata.isLookupURL(url) else { throw URLError(.badURL) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                    return
                }
                self.continuation = continuation
                let config = URLSessionConfiguration.ephemeral
                config.httpCookieStorage = nil
                config.httpShouldSetCookies = false
                config.urlCredentialStorage = nil
                config.urlCache = nil
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = 12
                config.timeoutIntervalForResource = 12
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                var request = URLRequest(url: url, timeoutInterval: 12)
                request.httpShouldHandleCookies = false
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let task = session.dataTask(with: request)
                self.session = session
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ output: Result<Output, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = output
        let continuation = self.continuation
        let session = self.session
        let task = self.task
        self.continuation = nil
        self.session = nil
        self.task = nil
        data.removeAll()
        lock.unlock()
        if case .failure = output { task?.cancel() }
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: output)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Lookup is a fixed public endpoint; no redirect is needed, including cross-host ones.
        completionHandler(nil)
        finish(.failure(URLError(.redirectToNonExistentLocation)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(Security)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              AppStoreMetadata.isLookupURL(url), http.statusCode == 200,
              http.expectedContentLength <= Int64(AppStoreMetadata.bodyLimit) else {
            completionHandler(.cancel)
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        lock.lock()
        self.response = http
        let active = result == nil
        lock.unlock()
        completionHandler(active ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        guard chunk.count <= AppStoreMetadata.bodyLimit - data.count else {
            lock.unlock()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        data.append(chunk)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let response = self.response
        let body = data
        lock.unlock()
        if let error { finish(.failure(error)) }
        else if let response { finish(.success((body, response))) }
        else { finish(.failure(URLError(.badServerResponse))) }
    }
}
