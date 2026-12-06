import Foundation
import XCTest
@testable import iPadn

final class TFDirectoryPolicyTests: XCTestCase {
    func testHomeAndDirectoryPagesStayInIsolatedBrowser() throws {
        XCTAssertEqual(TFDirectoryPolicy.home.absoluteString, "https://departures.to/apps")
        for address in [
            "https://departures.to/apps", "https://departures.to/apps/1234",
            "https://departures.to/search?q=example", "https://departures.to/apps#now-boarding",
            "https://departures.to:443/tags", "https://www.departures.to/apps"
        ] {
            XCTAssertEqual(TFDirectoryPolicy.destination(for: try XCTUnwrap(URL(string: address))), .directory, address)
        }
    }

    func testOnlyCanonicalAppleInvitationBecomesConfirmation() throws {
        let invitation = try XCTUnwrap(TFInvitation("https://testflight.apple.com/join/Ab12Cd34"))
        XCTAssertEqual(TFDirectoryPolicy.destination(for: invitation.url), .invitation(invitation))
        XCTAssertEqual(TFDirectoryPolicy.destination(for: try XCTUnwrap(URL(string: "https://testflight.apple.com:443/join/Ab12Cd34"))), .invitation(invitation))
    }

    func testRejectsDirectoryHostImpersonation() throws {
        try assertBlocked([
            "https://departures.to.evil.example/apps", "https://evil.example/?to=departures.to",
            "https://departures.to@evil.example/apps", "https://sub.departures.to/apps",
            "https://%64epartures.to/apps", "https://departures.to./apps"
        ])
    }

    func testRejectsNonWebSchemesAndInsecureHTTP() throws {
        try assertBlocked([
            "http://departures.to/apps", "file:///private/test.ipa", "javascript:alert(1)",
            "data:text/html,test", "itms-beta://testflight.apple.com/join/Ab12Cd34",
            "ipadn://download?url=https://departures.to/test.ipa"
        ])
    }

    func testRejectsEmbeddedCredentialsAndUnexpectedPorts() throws {
        try assertBlocked([
            "https://user:password@departures.to/apps", "https://departures.to:80/apps",
            "https://departures.to:444/apps", "https://testflight.apple.com:444/join/Ab12Cd34"
        ])
    }

    func testMalformedOrDisguisedInvitationNeverTriggersEnrollment() throws {
        try assertBlocked([
            "https://testflight.apple.com/join/short", "https://testflight.apple.com/join/Ab12Cd34?redirect=evil",
            "https://testflight.apple.com/join/Ab12Cd34#fragment", "https://testflight.apple.com/join/%41b12Cd34",
            "https://testflight.apple.com.evil.example/join/Ab12Cd34", "https://testflight.apple.com/apps"
        ])
    }

    func testConfirmationKeepsFirstTargetAndConsumesOnlyOnce() throws {
        let a = try XCTUnwrap(TFInvitation("https://testflight.apple.com/join/AAAA1111"))
        let b = try XCTUnwrap(TFInvitation("https://testflight.apple.com/join/BBBB2222"))
        var confirmation = TFInvitationConfirmation()
        XCTAssertEqual(confirmation.offer(a, accountIdentifier: "x@example.invalid"), true)
        XCTAssertEqual(confirmation.offer(b, accountIdentifier: "x@example.invalid"), false)
        XCTAssertEqual(confirmation.pending?.invitation.url.absoluteString, a.url.absoluteString)
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "x@example.invalid", isSignedIn: true), a)
        XCTAssertEqual(confirmation.pending == nil, true)
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "x@example.invalid", isSignedIn: true), nil)
    }

    func testCancelledOrChangedAccountCannotConfirmOldTarget() throws {
        let a = try XCTUnwrap(TFInvitation("https://testflight.apple.com/join/AAAA1111"))
        let b = try XCTUnwrap(TFInvitation("https://testflight.apple.com/join/BBBB2222"))
        var confirmation = TFInvitationConfirmation()
        confirmation.offer(a, accountIdentifier: "x@example.invalid")
        confirmation.cancel()
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "x@example.invalid", isSignedIn: true), nil)
        confirmation.offer(a, accountIdentifier: "x@example.invalid")
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "y@example.invalid", isSignedIn: true), nil)
        XCTAssertEqual(confirmation.pending == nil, true)
        confirmation.offer(a, accountIdentifier: "x@example.invalid")
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "x@example.invalid", isSignedIn: false), nil)
        XCTAssertEqual(confirmation.offer(b, accountIdentifier: "y@example.invalid"), true)
        XCTAssertEqual(confirmation.confirm(accountIdentifier: "y@example.invalid", isSignedIn: true), b)
        XCTAssertEqual(confirmation.offer(a, accountIdentifier: ""), false)
    }

    private func assertBlocked(_ addresses: [String]) throws {
        for address in addresses {
            XCTAssertEqual(TFDirectoryPolicy.destination(for: try XCTUnwrap(URL(string: address))), .blocked, address)
        }
    }
}
