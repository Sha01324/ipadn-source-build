import Foundation

/// Public directory navigation only. No URL accepted here performs enrollment.
enum TFDirectoryPolicy {
    static let home = URL(string: "https://departures.to/apps")!

    enum Destination: Equatable {
        case directory
        case invitation(TFInvitation)
        case blocked
    }

    static func destination(for url: URL) -> Destination {
        if let invitation = TFInvitation(url.absoluteString) { return .invitation(invitation) }
        let text = url.absoluteString
        guard let separator = text.range(of: "://") else { return .blocked }
        let authority = text[separator.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard ["departures.to", "departures.to:443", "www.departures.to", "www.departures.to:443"].contains(authority.lowercased()),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return .blocked }
        return .directory
    }
}
