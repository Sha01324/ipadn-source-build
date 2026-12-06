import Foundation
import Security

#if canImport(TestFlightKit)
import TestFlightKit

/// Keychain-backed TestFlight session metadata per DSID (L3 persistence).
///
/// Security & invariant boundaries:
/// - PET and account passwords are NEVER stored here.
/// - Mac Store cookies stay in `AccountScope`. Partial iOS bridge cookies stay in this
///   same protected session record, so relaunch cannot pair a new session with an old Mac jar.
/// - Stored in Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, matching `KeychainStore`.
struct StoredTFSession: Codable, Equatable {
    let dsid: String
    let email: String
    let sessionID: String
    let accountID: String
    let baseHeaders: [String: String]
    let storeFront: String
    let updatedAt: Date
    /// Optional for backward-compatible decoding of existing Mac sessions.
    var bridgeCookies: [String: String]? = nil

    var amdm: String? {
        baseHeaders["X-Apple-AMD-M"]
    }

    var tfSession: TFSession {
        TFSession(id: sessionID, dsid: dsid, account: accountID, baseHeaders: baseHeaders)
    }
}

/// Persists `TFSession` in Keychain (per DSID) and non-sensitive catalog/detail metadata
/// on disk under `Documents/TestFlight/cache/` so switching accounts or relaunching renders
/// immediately without re-running GSA 2FA.
enum TFSessionStore {
    private static let lastAccountKey = "tf.lastAccountEmail"

    private static var service: String {
        (Bundle.main.bundleIdentifier ?? "iPadn") + (LocalResources.isPreview ? ".preview.tf-sessions" : ".tf-sessions")
    }

    private static let keychainAccount = "tf-sessions-v1"

    // MARK: - Last Viewed Account

    static var lastAccountEmail: String? {
        get { UserDefaults.standard.string(forKey: lastAccountKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastAccountKey) }
    }

    // MARK: - Keychain Sessions (keyed by dsid)

    private static func query() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
        ]
    }

    private enum StorageError: Error { case unavailable }

    private static func loadAll() throws -> [String: StoredTFSession] {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data else { throw StorageError.unavailable }
        return try JSONDecoder().decode([String: StoredTFSession].self, from: data)
    }

    private static func saveAll(_ map: [String: StoredTFSession]) throws {
        let data = try JSONEncoder().encode(map)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query() as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query()
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw StorageError.unavailable }
        } else if status != errSecSuccess { throw StorageError.unavailable }
    }

    @discardableResult
    static func save(session: TFSession, context: TFContext, email: String,
                     read: () throws -> [String: StoredTFSession] = { try loadAll() },
                     write: ([String: StoredTFSession]) throws -> Void = { try saveAll($0) }) -> Bool {
        guard !session.dsid.isEmpty, !session.id.isEmpty, session.dsid == context.dsid,
              !AppleAccount.normalizedIdentifier(email).isEmpty else { return false }
        do {
        // A locked/corrupt Keychain is not an empty store: never overwrite other accounts.
        var map = try read()
        map[session.dsid] = StoredTFSession(
            dsid: session.dsid,
            email: AppleAccount.normalizedIdentifier(email),
            sessionID: session.id,
            accountID: session.account,
            baseHeaders: session.baseHeaders.isEmpty ? context.headers : session.baseHeaders,
            storeFront: context.storefront,
            updatedAt: Date(),
            bridgeCookies: context.headers["X-Apple-TestFlight-iOS"] == "1" ? context.storeCookies : nil
        )
        try write(map)
        return true
        } catch { return false }
    }

    static func load(dsid: String, email: String = "") -> StoredTFSession? {
        guard let map = try? loadAll() else { return nil }
        return matchingSession(in: map, dsid: dsid, email: email)
    }

    /// Pure identity check; offline fixtures never need to touch Keychain.
    static func matchingSession(in map: [String: StoredTFSession], dsid: String, email: String) -> StoredTFSession? {
        let cleanDsid = dsid.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = AppleAccount.normalizedIdentifier(email)
        if !cleanDsid.isEmpty {
            guard let direct = map[cleanDsid], direct.dsid == cleanDsid,
                  normalized.isEmpty || AppleAccount.normalizedIdentifier(direct.email) == normalized,
                  !direct.sessionID.isEmpty else { return nil }
            return direct
        }
        guard !normalized.isEmpty else { return nil }
        return map.values
            .filter { AppleAccount.normalizedIdentifier($0.email) == normalized }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first
    }

    static func hasSession(dsid: String, email: String = "") -> Bool {
        load(dsid: dsid, email: email) != nil
    }

    @discardableResult
    static func delete(dsid: String, email: String = "") -> Bool {
        removeDetailCache(dsid: dsid)
        guard var map = try? loadAll() else { return false }
        var removedDsids = Set<String>()
        let cleanDsid = dsid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDsid.isEmpty {
            map.removeValue(forKey: cleanDsid)
            removedDsids.insert(cleanDsid)
        }
        let normalized = AppleAccount.normalizedIdentifier(email)
        if !normalized.isEmpty {
            for key in map.keys where AppleAccount.normalizedIdentifier(map[key]?.email ?? "") == normalized {
                map.removeValue(forKey: key)
                removedDsids.insert(key)
            }
        }
        for removed in removedDsids {
            AccountScope.remove(dsid: removed)
            removeDetailCache(dsid: removed)
            if let file = catalogFile(dsid: removed) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        do { try saveAll(map); return true } catch { return false }
    }

    /// Removes orphaned sessions, cookie jars and catalog caches for accounts that were deleted in `AccountsView`.
    @discardableResult
    static func prune(keepingAccounts accounts: [AppleAccount]) -> Bool {
        let keptDsids = Set(accounts.map { $0.dsid.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let keptEmails = Set(accounts.map { AppleAccount.normalizedIdentifier($0.id) }.filter { !$0.isEmpty })
        guard var map = try? loadAll() else { return false }
        let removed = map.filter { dsid, entry in
            !keptDsids.contains(dsid) && !keptEmails.contains(AppleAccount.normalizedIdentifier(entry.email))
        }
        guard !removed.isEmpty else {
            if accounts.isEmpty { AccountScope.clearSharedCookies() }
            return true
        }
        for (dsid, _) in removed {
            map.removeValue(forKey: dsid)
            AccountScope.remove(dsid: dsid)
            removeDetailCache(dsid: dsid)
            if let file = catalogFile(dsid: dsid) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        if accounts.isEmpty { AccountScope.clearSharedCookies() }
        do { try saveAll(map); return true } catch { return false }
    }

    // MARK: - Non-Sensitive Disk Cache (Catalog + v3 App Details)

    private static func safeDigits(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return trimmed
    }

    private static func safePathComponent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }),
              !trimmed.contains("..") else { return nil }
        return trimmed
    }

    private static func cacheDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appendingPathComponent("TestFlight/cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func catalogFile(dsid: String) -> URL? {
        guard let safe = safeDigits(dsid) else { return nil }
        return cacheDirectory().appendingPathComponent("catalog-\(safe).json")
    }

    private static func detailDirectory(dsid: String, cacheRoot: URL?) -> URL? {
        guard let safe = safeDigits(dsid) else { return nil }
        return (cacheRoot ?? cacheDirectory()).appendingPathComponent("details-\(safe)", isDirectory: true)
    }

    private static func detailFile(appID: String, dsid: String, cacheRoot: URL?) -> URL? {
        guard let safe = safePathComponent(appID),
              let directory = detailDirectory(dsid: dsid, cacheRoot: cacheRoot) else { return nil }
        return directory.appendingPathComponent("detail-\(safe).json")
    }

    /// No fallback to legacy global details: availability/build access belongs to one account.
    static func removeDetailCache(dsid: String, cacheRoot: URL? = nil) {
        guard let directory = detailDirectory(dsid: dsid, cacheRoot: cacheRoot) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    static func saveCatalog(_ apps: [TFBetaApp], dsid: String) {
        guard let file = catalogFile(dsid: dsid), let data = try? JSONEncoder().encode(apps) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Returns `nil` when no catalog cache file exists for this DSID, or the decoded list
    /// (which may be empty `[]` for an authenticated account that currently has 0 beta apps).
    static func loadCachedCatalog(dsid: String) -> [TFBetaApp]? {
        guard let file = catalogFile(dsid: dsid),
              let data = try? Data(contentsOf: file),
              let apps = try? JSONDecoder().decode([TFBetaApp].self, from: data) else {
            return nil
        }
        return apps
    }

    static func loadCatalog(dsid: String) -> [TFBetaApp] {
        loadCachedCatalog(dsid: dsid) ?? []
    }

    static func saveDetail(_ detail: TFAppDetail, dsid: String, cacheRoot: URL? = nil) {
        guard let file = detailFile(appID: detail.appID, dsid: dsid, cacheRoot: cacheRoot),
              let data = try? JSONEncoder().encode(detail) else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch { return }
    }

    static func loadDetail(appID: String, dsid: String, cacheRoot: URL? = nil) -> TFAppDetail? {
        guard let file = detailFile(appID: appID, dsid: dsid, cacheRoot: cacheRoot),
              let data = try? Data(contentsOf: file),
              let detail = try? JSONDecoder().decode(TFAppDetail.self, from: data) else {
            return nil
        }
        return detail
    }
}
#endif
