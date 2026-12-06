import Foundation

/// Cancellation and pause/resume handle shared between the UI and the transfer in flight.
public final class TFTransferHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    private var paused = false
    private var pauseContinuation: CheckedContinuation<Void, Error>?
    private var pausedResumeData: Data?
    private var transferID = UUID()

    // A reused handle must never import resume requests (and their Cookie headers) from a prior download.
    func beginTransfer() -> UUID {
        lock.lock()
        defer { lock.unlock() }
        transferID = UUID()
        task = nil
        pausedResumeData = nil
        return transferID
    }

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused && !cancelled
    }

    public func pause() {
        lock.lock()
        guard !cancelled, !paused else {
            lock.unlock()
            return
        }
        paused = true
        let task = self.task
        lock.unlock()
        task?.cancel(byProducingResumeData: { [weak self] data in
            guard let self, let data, !data.isEmpty else { return }
            self.storePausedResumeData(data, task: task)
        })
    }

    public func resume() {
        lock.lock()
        guard !cancelled, paused else {
            lock.unlock()
            return
        }
        paused = false
        let continuation = pauseContinuation
        pauseContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        paused = false
        pausedResumeData = nil
        let task = self.task
        let continuation = pauseContinuation
        pauseContinuation = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(throwing: TFError.cancelled)
    }

    func attach(_ task: URLSessionDownloadTask, transferID: UUID) {
        lock.lock()
        guard self.transferID == transferID else {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        let cancelled = self.cancelled
        let paused = self.paused
        lock.unlock()
        if cancelled {
            task.cancel()
        } else if paused {
            task.cancel(byProducingResumeData: { [weak self] data in
                guard let self, let data, !data.isEmpty else { return }
                self.storePausedResumeData(data, task: task)
            })
        }
    }

    func storePausedResumeData(_ data: Data, task: URLSessionDownloadTask?) {
        lock.lock()
        if !cancelled, let task, self.task === task {
            pausedResumeData = data
        }
        lock.unlock()
    }

    func takePausedResumeData(transferID: UUID) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard self.transferID == transferID else { return nil }
        let data = pausedResumeData
        pausedResumeData = nil
        return data
    }

    public func waitWhilePaused() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: TFError.cancelled)
                    return
                }
                if !paused {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if let previous = pauseContinuation {
                    previous.resume(throwing: TFError.cancelled)
                }
                pauseContinuation = continuation
                lock.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }
}

private struct TFTransferPausedError: Error {
    let resumeData: Data?
}

private struct TFBackgroundFallbackError: Error {}

/// Process-wide background `URLSession` hub for TestFlight CDN downloads so transfers
/// keep running in `nsurlsessiond` when iPadn moves to the background or the screen locks.
/// Falls back cleanly to foreground `TFNet.configuration()` on `-3000` / permission errors
/// or when direct proxy-bypass mode is requested.
final class TFBackgroundSessionHub: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = TFBackgroundSessionHub(isolatedCookies: false)
    static let isolated = TFBackgroundSessionHub(isolatedCookies: true)

    static func hub(isolatedCookies: Bool) -> TFBackgroundSessionHub {
        isolatedCookies ? isolated : shared
    }

    static func hub(identifier: String) -> TFBackgroundSessionHub? {
        if identifier == TFTransfer.backgroundSessionIdentifier { return shared }
        if identifier == TFTransfer.backgroundSessionIdentifier(isolatedCookies: true) { return isolated }
        return nil
    }

    let isolatedCookies: Bool

    private init(isolatedCookies: Bool) {
        self.isolatedCookies = isolatedCookies
        super.init()
    }

    static func configuration(isolatedCookies: Bool) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: TFTransfer.backgroundSessionIdentifier(isolatedCookies: isolatedCookies))
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        if isolatedCookies {
            config.httpCookieStorage = nil
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
        }
        return config
    }

    private let lock = NSLock()
    private var attempts: [String: TFTransferAttempt] = [:]
    private var _preferForeground = false
    private var _backgroundUnavailable = false
    private var backgroundCompletion: (@Sendable () -> Void)?

    private let sessionLock = NSLock()
    private var storedSession: URLSession?
    private var session: URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let storedSession { return storedSession }
        let created = URLSession(configuration: Self.configuration(isolatedCookies: isolatedCookies),
                                 delegate: self, delegateQueue: nil)
        storedSession = created
        return created
    }

    var preferForeground: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _preferForeground }
        set { lock.lock(); _preferForeground = newValue; lock.unlock() }
    }

    var shouldUseForeground: Bool {
        lock.lock(); defer { lock.unlock() }
        return _preferForeground || _backgroundUnavailable
    }

    func markBackgroundUnavailable() {
        lock.lock()
        _backgroundUnavailable = true
        lock.unlock()
    }

    func setBackgroundCompletion(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let previous = backgroundCompletion
        backgroundCompletion = {
            previous?()
            handler()
        }
        let idle = attempts.isEmpty
        lock.unlock()
        // Touch the lazy session so iOS delivers pending delegate events for this identifier.
        _ = session
        if idle {
            // Wait for urlSessionDidFinishEvents(forBackgroundURLSession:) from UIKit/CFNetwork.
        }
    }

    func register(taskID: String, attempt: TFTransferAttempt) -> URLSession {
        lock.lock()
        attempts[taskID] = attempt
        lock.unlock()
        return session
    }

    func unregister(taskID: String) {
        lock.lock()
        attempts.removeValue(forKey: taskID)
        lock.unlock()
    }

    private func attempt(for task: URLSessionTask) -> TFTransferAttempt? {
        guard let key = task.taskDescription else { return nil }
        lock.lock(); defer { lock.unlock() }
        return attempts[key]
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        attempt(for: downloadTask)?.handleDidWriteData(
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let target = attempt(for: downloadTask) else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        target.handleDidFinishDownloading(downloadTask: downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = task.taskDescription
        let target: TFTransferAttempt? = {
            guard let key else { return nil }
            lock.lock(); defer { lock.unlock() }
            return attempts.removeValue(forKey: key)
        }()
        target?.handleDidComplete(error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let completion = backgroundCompletion
        backgroundCompletion = nil
        lock.unlock()
        guard let completion else { return }
        DispatchQueue.main.async {
            completion()
        }
    }
}

/// CDN transfer with progress, pause/resume, cancellation and a bounded retry policy.
///
/// Attempt 1 is fresh. On failure the caller re-reads the install metadata: a changed URL
/// means the `accessKey` rotated, so the file is fetched again from scratch; an unchanged
/// URL falls back to `resumeData`. One more full retry is allowed, then the failure is final.
/// User-initiated pauses suspend using `resumeData` without consuming retry attempts.
public enum TFTransfer {

    public static var backgroundSessionIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "app.local.iPadn") + ".background.tf.downloads"
    }

    public static func backgroundSessionIdentifier(isolatedCookies: Bool) -> String {
        backgroundSessionIdentifier + (isolatedCookies ? ".isolated-cookies" : "")
    }

    public static var preferForegroundSession: Bool {
        get { TFBackgroundSessionHub.shared.preferForeground }
        set {
            TFBackgroundSessionHub.shared.preferForeground = newValue
            TFBackgroundSessionHub.isolated.preferForeground = newValue
        }
    }

    /// Returns false for another feature's identifier; the caller retains its completion.
    @discardableResult
    public static func handleBackgroundEvents(identifier: String,
                                              completionHandler: @escaping @Sendable () -> Void) -> Bool {
        guard let hub = TFBackgroundSessionHub.hub(identifier: identifier) else { return false }
        hub.setBackgroundCompletion(completionHandler)
        return true
    }

    public static func handleBackgroundEvents(completionHandler: @escaping @Sendable () -> Void) {
        handleBackgroundEvents(identifier: backgroundSessionIdentifier, completionHandler: completionHandler)
    }

    public struct Outcome {
        public var bytes: Int
        public var attempts: [String]
    }

    static func isResumeDataCompatible(_ data: Data?, usingBackground: Bool,
                                       isolatedCookies: Bool = false) -> Bool {
        guard let data, !data.isEmpty else { return false }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let bgID = plist["NSURLSessionResumeInfoBackgroundIdentifier"] as? String, !bgID.isEmpty {
            return usingBackground && bgID == backgroundSessionIdentifier(isolatedCookies: isolatedCookies)
        }
        // Opaque foreground data is accepted only inside this download's fixed Cookie policy.
        return true
    }

    static func isBackgroundFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain,
           ns.code == NSURLErrorCannotCreateFile || ns.code == NSURLErrorCannotWriteToFile {
            return true
        }
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain,
           ns.code == Int(EACCES) || ns.code == Int(EPERM) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isBackgroundFileError(underlying)
        }
        return false
    }

    public static func download(url: URL, to destination: URL,
                                handle: TFTransferHandle,
                                isolatedCookies: Bool = false,
                                progress: @escaping @Sendable (Int64, Int64) -> Void,
                                onResume: (@Sendable () -> Void)? = nil,
                                onForegroundFallback: (@Sendable () -> Void)? = nil,
                                refresh: () async throws -> URL?,
                                log: @escaping @Sendable (String) -> Void) async throws -> Outcome {
        let transferID = handle.beginTransfer()
        let hub = TFBackgroundSessionHub.hub(isolatedCookies: isolatedCookies)
        var attempts: [String] = []
        var resumeData: Data?
        var current = url
        var failureCount = 0

        while failureCount < 3 {
            if handle.isCancelled { throw TFError.cancelled }
            if handle.isPaused {
                try await handle.waitWhilePaused()
                if handle.isCancelled { throw TFError.cancelled }
                onResume?()
            }
            let useBackground = !hub.shouldUseForeground && TFNet.mode != .direct
            if !useBackground {
                onForegroundFallback?()
            }
            let effectiveResume = isResumeDataCompatible(resumeData, usingBackground: useBackground,
                                                          isolatedCookies: isolatedCookies) ? resumeData : nil
            let attemptIndex = failureCount + 1
            do {
                let attempt = TFTransferAttempt(handle: handle, progress: progress, useBackground: useBackground,
                                                isolatedCookies: isolatedCookies, transferID: transferID)
                let (temporary, response) = try await attempt.run(url: current, resume: effectiveResume)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                defer { try? FileManager.default.removeItem(at: temporary) }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporary, to: destination)
                let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? -1
                attempts.append("#\(attemptIndex) ok " + String(bytes) + " B (HTTP " + String(status)
                                + (effectiveResume == nil ? ", fresh" : ", resumed")
                                + (useBackground ? ", bg" : ", fg") + ")")
                log("cdn: " + attempts.joined(separator: "; "))
                return Outcome(bytes: bytes, attempts: attempts)
            } catch is TFBackgroundFallbackError {
                if handle.isCancelled { throw TFError.cancelled }
                hub.markBackgroundUnavailable()
                resumeData = nil
                onForegroundFallback?()
                log("cdn: background session unavailable, falling back to foreground session")
                continue
            } catch let paused as TFTransferPausedError {
                if handle.isCancelled { throw TFError.cancelled }
                let captured = paused.resumeData ?? handle.takePausedResumeData(transferID: transferID)
                if let captured, !captured.isEmpty {
                    resumeData = captured
                }
                log("cdn: paused (" + (resumeData == nil ? "no resume data" : "resume data \(resumeData!.count) B") + ")")
                try await handle.waitWhilePaused()
                if handle.isCancelled { throw TFError.cancelled }
                if let late = handle.takePausedResumeData(transferID: transferID), !late.isEmpty {
                    resumeData = late
                }
                onResume?()
                continue
            } catch {
                if handle.isCancelled { throw TFError.cancelled }
                if case TFError.cancelled = error { throw TFError.cancelled }
                if useBackground && isBackgroundFileError(error) {
                    hub.markBackgroundUnavailable()
                    resumeData = nil
                    onForegroundFallback?()
                    log("cdn: background file error (\((error as NSError).code)), retrying in foreground")
                    continue
                }
                failureCount += 1
                let failure = error as NSError
                resumeData = failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                attempts.append("#\(failureCount) failed " + String(failure.code)
                                + (resumeData == nil ? ", no resume data" : ", resume data ok"))
                log("cdn: attempt " + String(failureCount) + " failed (" + String(failure.code) + ")"
                    + (resumeData == nil ? "" : ", have resume data"))
                if failureCount >= 3 { break }

                var renewed: URL?
                do { renewed = try await refresh() } catch { renewed = nil }
                if let renewed, renewed != current {
                    log("cdn: install refreshed, URL changed (accessKey rotated)")
                    current = renewed
                    resumeData = nil
                }
            }
        }
        throw TFError.networkLost
    }
}

/// One download attempt with `didWriteData` progress, throttled to 4 Hz.
final class TFTransferAttempt: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let handle: TFTransferHandle
    private let progress: @Sendable (Int64, Int64) -> Void
    private let useBackground: Bool
    private let isolatedCookies: Bool
    private let transferID: UUID
    private var hub: TFBackgroundSessionHub { .hub(isolatedCookies: isolatedCookies) }
    private let taskID = UUID().uuidString
    private var continuation: CheckedContinuation<(URL, URLResponse?), Error>?
    private var foregroundSession: URLSession?
    private var saved: URL?
    private var response: URLResponse?
    private var failure: Error?
    private var finished = false
    private var lastEmit: CFAbsoluteTime = 0

    init(handle: TFTransferHandle, progress: @escaping @Sendable (Int64, Int64) -> Void,
         useBackground: Bool = false, isolatedCookies: Bool = false, transferID: UUID) {
        self.handle = handle
        self.progress = progress
        self.useBackground = useBackground
        self.isolatedCookies = isolatedCookies
        self.transferID = transferID
    }

    deinit {
        if useBackground {
            hub.unregister(taskID: taskID)
        } else {
            foregroundSession?.invalidateAndCancel()
        }
    }

    func run(url: URL, resume: Data?) async throws -> (URL, URLResponse?) {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            var request = URLRequest(url: url)
            request.timeoutInterval = 300
            let session: URLSession
            if useBackground {
                session = hub.register(taskID: taskID, attempt: self)
            } else {
                let fg = URLSession(configuration: TFNet.configuration(cookieStorage: isolatedCookies ? nil : .shared,
                                                                       acceptCookies: isolatedCookies ? false : nil), delegate: self, delegateQueue: nil)
                self.foregroundSession = fg
                session = fg
            }
            let task: URLSessionDownloadTask
            if let resume, !resume.isEmpty {
                task = session.downloadTask(withResumeData: resume)
            } else {
                task = session.downloadTask(with: request)
            }
            if useBackground {
                task.taskDescription = taskID
            }
            handle.attach(task, transferID: transferID)
            task.resume()
        }
    }

    // MARK: URLSessionDownloadDelegate (foreground session)

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        handleDidWriteData(totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        handleDidFinishDownloading(downloadTask: downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handleDidComplete(error: error)
    }

    // MARK: Shared delegate handlers

    func handleDidWriteData(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastEmit >= 0.25 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        lastEmit = now
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func handleDidFinishDownloading(downloadTask: URLSessionDownloadTask, location: URL) {
        response = downloadTask.response
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            saved = nil
            failure = TFError.http(status: http.statusCode,
                                   path: downloadTask.currentRequest?.url?.path ?? "/cdn",
                                   body: "")
            return
        }
        let copy = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString + ".part")
        do {
            try? FileManager.default.removeItem(at: copy)
            do {
                try FileManager.default.moveItem(at: location, to: copy)
            } catch {
                try FileManager.default.copyItem(at: location, to: copy)
                try? FileManager.default.removeItem(at: location)
            }
            saved = copy
        } catch {
            try? FileManager.default.removeItem(at: copy)
            saved = nil
            failure = (useBackground && TFTransfer.isBackgroundFileError(error))
                ? TFBackgroundFallbackError()
                : error
        }
    }

    func handleDidComplete(error: Error?) {
        if let error {
            if let saved {
                try? FileManager.default.removeItem(at: saved)
                self.saved = nil
            }
            if handle.isPaused && !handle.isCancelled {
                let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                finish(.failure(TFTransferPausedError(resumeData: data)))
            } else if (error as NSError).code == NSURLErrorCancelled || handle.isCancelled {
                finish(.failure(TFError.cancelled))
            } else if useBackground && TFTransfer.isBackgroundFileError(error) {
                finish(.failure(TFBackgroundFallbackError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        guard let saved else {
            finish(.failure(failure ?? TFError.networkLost))
            return
        }
        finish(.success((saved, response)))
    }

    private func finish(_ result: Result<(URL, URLResponse?), Error>) {
        guard !finished else { return }
        finished = true
        if useBackground {
            hub.unregister(taskID: taskID)
        } else {
            foregroundSession?.invalidateAndCancel()
        }
        switch result {
        case let .success(value): continuation?.resume(returning: value)
        case let .failure(error): continuation?.resume(throwing: error)
        }
        continuation = nil
    }
}
