import Foundation

/// Public invitation links only. Parsing never fetches a URL or joins a beta.
/// Enrollment is performed only by the model's explicitly confirmed action.
struct TFInvitation: Equatable, Identifiable {
    let code: String
    var id: String { code }
    var url: URL { URL(string: "https://testflight.apple.com/join/" + code)! }

    init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Validate the literal authority before Foundation decodes host escapes.
        guard let schemeEnd = text.range(of: "://"),
              text[..<schemeEnd.lowerBound].lowercased() == "https" else { return nil }
        let authority = text[schemeEnd.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard authority.utf8.allSatisfy({ $0 < 128 }),
              ["testflight.apple.com", "testflight.apple.com:443"].contains(authority.lowercased()) else { return nil }
        guard let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https",
              parts.host?.lowercased() == "testflight.apple.com",
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 3, path[0].isEmpty, path[1] == "join",
              path[2].count == 8,
              path[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        code = String(path[2])
    }
}

/// A confirmation owns one immutable target until it is consumed or cancelled.
/// Callers pass the same normalized account identifier used by the account model.
struct TFInvitationConfirmation {
    struct Pending: Equatable {
        let invitation: TFInvitation
        let accountIdentifier: String
    }
    private(set) var pending: Pending?

    @discardableResult
    mutating func offer(_ invitation: TFInvitation, accountIdentifier: String) -> Bool {
        guard pending == nil, !accountIdentifier.isEmpty else { return false }
        pending = Pending(invitation: invitation, accountIdentifier: accountIdentifier)
        return true
    }

    mutating func cancel() { pending = nil }

    mutating func confirm(accountIdentifier: String, isSignedIn: Bool) -> TFInvitation? {
        defer { cancel() }
        guard let selected = pending, isSignedIn,
              selected.accountIdentifier == accountIdentifier else { return nil }
        return selected.invitation
    }
}
