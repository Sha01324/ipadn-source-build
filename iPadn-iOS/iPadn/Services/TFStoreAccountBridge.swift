import Foundation
#if canImport(TestFlightKit)
import TestFlightKit

/// In-memory projection only: never copies the account password or reads the shared cookie jar.
enum TFStoreAccountBridge {
    struct Snapshot: Sendable {
        let email: String
        let dsid: String
        let passwordToken: String
        let cookie: String
        let storefront: String
        let guid: String

        init(account: AppleAccount, guid: String) {
            email = account.id
            dsid = account.dsid
            passwordToken = account.passwordToken
            cookie = account.cookie
            storefront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
            self.guid = guid
        }
    }

    enum Failure: Error, Equatable {
        case invalidCredentials, accountMismatch, missingProof
    }

    static func context(snapshot: Snapshot, expectedEmail: String, expectedDSID: String,
                        proof: [String: String], cookies preferredCookies: [String: String]? = nil,
                        hardware20: Data = TFIdentity.hardware20()) throws -> TFContext {
        guard !AppleAccount.normalizedIdentifier(expectedEmail).isEmpty,
              AppleAccount.normalizedIdentifier(snapshot.email) == AppleAccount.normalizedIdentifier(expectedEmail),
              snapshot.dsid == expectedDSID else { throw Failure.accountMismatch }
        guard !snapshot.dsid.isEmpty, snapshot.dsid.allSatisfy({ $0.isASCII && $0.isNumber }),
              let numericDSID = Int64(snapshot.dsid), numericDSID > 0,
              snapshot.guid.count == 12, snapshot.guid.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              !snapshot.passwordToken.isEmpty, hardware20.count == 20 else { throw Failure.invalidCredentials }
        guard let amdM = proof["X-Apple-AMD-M"], !amdM.isEmpty else { throw Failure.missingProof }
        var cookies: [String: String] = [:]
        if let preferredCookies {
            cookies = preferredCookies
        } else {
            guard !containsLineBreak(snapshot.cookie) else { throw Failure.invalidCredentials }
            for field in snapshot.cookie.split(separator: ";") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !value.isEmpty, !containsLineBreak(name),
                      !containsLineBreak(value) else { throw Failure.invalidCredentials }
                if let old = cookies[name], old != value { throw Failure.invalidCredentials }
                cookies[name] = value
            }
        }
        guard cookies.allSatisfy({ !containsLineBreak($0.key) && !containsLineBreak($0.value) }) else {
            throw Failure.invalidCredentials
        }
        if let reported = cookies["X-Dsid"], reported != snapshot.dsid { throw Failure.accountMismatch }
        for name in cookies.keys {
            for prefix in ["mt-tkn-", "mz_at0-", "mz_at_mau-", "mz_at_ssl-"] where name.hasPrefix(prefix) {
                guard String(name.dropFirst(prefix.count)) == snapshot.dsid else { throw Failure.accountMismatch }
            }
        }
        let allowed = Set(StoreContextBuilder.allowedNames(dsid: snapshot.dsid))
        cookies = cookies.filter { allowed.contains($0.key) && !$0.value.isEmpty }
        guard ["mz_at_ssl-", "mz_at0-", "mt-tkn-"].contains(where: { cookies[$0 + snapshot.dsid] != nil }) else {
            throw Failure.invalidCredentials
        }
        cookies["X-Dsid"] = snapshot.dsid
        let storefront = snapshot.storefront.isEmpty ? "143441-1,29" : snapshot.storefront
        var headers = [
            "User-Agent": TFConstants.agent,
            "X-Apple-AMD-M": amdM,
            "X-Token": snapshot.passwordToken,
            "X-Apple-Store-Front": storefront,
            "X-Apple-Device-Model": "iPhone17,2",
            "X-Apple-TA-Device": "iPhone17,2",
            "X-Apple-TestFlight-iOS": "1",
            "X-Apple-Rosetta-Available": "0"
        ]
        if let amd = proof["X-Apple-AMD"], !amd.isEmpty { headers["X-Apple-AMD"] = amd }
        guard headers.values.allSatisfy({ !containsLineBreak($0) }) else { throw Failure.invalidCredentials }
        let body: [String: Any] = [
            "deviceModel": "iPhone17,2", "deviceName": "iPadn", "dsId": numericDSID,
            "deviceVendorId": hardware20.prefix(16).map { String(format: "%02X", $0) }.joined(),
            "storeFrontIdentifier": storefront.components(separatedBy: ",")[0], "storeCookies": cookies
        ]
        return TFContext(body: try JSONSerialization.data(withJSONObject: body), hardware20: hardware20,
                         storefront: storefront, headers: headers, dsid: snapshot.dsid, storeCookies: cookies)
    }

    // CRLF is one Swift Character; check scalars so either byte is rejected on every platform.
    private static func containsLineBreak(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value == 0x0D || $0.value == 0x0A }
    }

    /// One handshake, with cancellation checked even if an injected/native dependency ignores it.
    static func connect(snapshot: Snapshot, expectedEmail: String, expectedDSID: String,
                        cookies: [String: String]? = nil,
                        loadProof: () async throws -> [String: String]?,
                        authenticate: (TFContext) async throws -> TFSession) async throws -> (TFContext, TFSession) {
        try Task.checkCancellation()
        guard !AppleAccount.normalizedIdentifier(expectedEmail).isEmpty,
              AppleAccount.normalizedIdentifier(snapshot.email) == AppleAccount.normalizedIdentifier(expectedEmail),
              snapshot.dsid == expectedDSID else { throw Failure.accountMismatch }
        guard let proof = try await loadProof() else { throw Failure.missingProof }
        try Task.checkCancellation()
        let context = try context(snapshot: snapshot, expectedEmail: expectedEmail,
                                  expectedDSID: expectedDSID, proof: proof, cookies: cookies)
        let session: TFSession
        var usedContext = context
        do {
            session = try await authenticate(context)
        } catch {
            try Task.checkCancellation()
            // An expired TF jar must not hide a still-valid AppStore login. Try that distinct set once.
            guard cookies != nil, requiresReauthentication(error),
                  case TFError.http(let status, _, _) = error, status == 401 || status == 403 else { throw error }
            let fallback = try self.context(snapshot: snapshot, expectedEmail: expectedEmail,
                                            expectedDSID: expectedDSID, proof: proof)
            guard fallback.storeCookies != context.storeCookies else { throw error }
            usedContext = fallback
            session = try await authenticate(fallback)
        }
        try Task.checkCancellation()
        guard session.dsid == usedContext.dsid, !session.id.isEmpty else { throw Failure.accountMismatch }
        return (usedContext, session)
    }

    static func requiresReauthentication(_ error: Error) -> Bool {
        if let failure = error as? Failure { return failure != .accountMismatch }
        if case TFError.http(let status, _, _) = error { return status == 401 || status == 403 }
        return false
    }
}
#endif
