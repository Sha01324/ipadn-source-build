import XCTest
@testable import iPadn
#if canImport(TestFlightKit)
import TestFlightKit
#endif

/// Offline only: no default session-store closures, AccountScope or real URLSession calls.
final class TFSessionFeatureTests: XCTestCase {
    func testInvitationAcceptsOnlyCanonicalAppleJoinLinks() throws {
        for input in ["https://testflight.apple.com/join/Ab12Cd34",
                      "HTTPS://TESTFLIGHT.APPLE.COM/join/Ab12Cd34",
                      "https://testflight.apple.com:443/join/Ab12Cd34",
                      " \nhttps://testflight.apple.com/join/Ab12Cd34\t "] {
            let invitation = try XCTUnwrap(TFInvitation(input), input)
            XCTAssertEqual(invitation.code, "Ab12Cd34")
            XCTAssertEqual(invitation.id, "Ab12Cd34")
            XCTAssertEqual(invitation.url.absoluteString, "https://testflight.apple.com/join/Ab12Cd34")
        }
    }

    func testInvitationRejectsMaliciousHostsCredentialsAndPorts() {
        for input in ["http://testflight.apple.com/join/Ab12Cd34",
                      "//testflight.apple.com/join/Ab12Cd34",
                      "https://testflight.apple.com.evil.example/join/Ab12Cd34",
                      "https://eviltestflight.apple.com/join/Ab12Cd34",
                      "https://testflight.apple.com./join/Ab12Cd34",
                      "https://testflight.apple.com@evil.example/join/Ab12Cd34",
                      "https://evil.example@testflight.apple.com/join/Ab12Cd34",
                      "https://user:pass@testflight.apple.com/join/Ab12Cd34",
                      "https://@testflight.apple.com/join/Ab12Cd34",
                      "https://%74estflight.apple.com/join/Ab12Cd34",
                      "https://testflight%2Eapple.com/join/Ab12Cd34",
                      "https://testflight.apple.com:80/join/Ab12Cd34",
                      "https://testflight.apple.com:444/join/Ab12Cd34",
                      "https://testflight。apple.com/join/Ab12Cd34",
                      "https://testflіght.apple.com/join/Ab12Cd34"] {
            XCTAssertNil(TFInvitation(input), input)
        }
    }

    func testInvitationRejectsPathQueryFragmentAndEncodedWhitespace() {
        for input in ["Ab12Cd34", "", "https://testflight.apple.com",
                      "https://testflight.apple.com/join/Ab12Cd3",
                      "https://testflight.apple.com/join/Ab12Cd345",
                      "https://testflight.apple.com/Join/Ab12Cd34",
                      "https://testflight.apple.com//join/Ab12Cd34",
                      "https://testflight.apple.com/join/Ab12Cd34/",
                      "https://testflight.apple.com/join/Ab12Cd34/extra",
                      "https://testflight.apple.com/else/../join/Ab12Cd34",
                      "https://testflight.apple.com/join/Ab12Cd34?",
                      "https://testflight.apple.com/join/Ab12Cd34?next=https://evil.example",
                      "https://testflight.apple.com/join/Ab12Cd34#",
                      "https://testflight.apple.com/join/Ab12Cd34#anything",
                      "https://testflight.apple.com/%6Aoin/Ab12Cd34",
                      "https://testflight.apple.com/join/%41b12Cd34",
                      "https://testflight.apple.com/join/Ab12Cd34%2f",
                      "https://testflight.apple.com/join/Ab12%20Cd",
                      "https://testflight.apple.com/join/Ab12%09Cd",
                      "https://testflight.apple.com/join/Ab12%0aCd",
                      "https://testflight.apple.com/join/Ab12%0dCd",
                      "https://testflight.apple.com/join/Ab12%00Cd",
                      "https://testflight.apple.com/join/Ab12+Cd3",
                      "https://testflight.apple.com/join/Ａb12Cd34",
                      "https://testflight.apple.com/join/Ab12 Cd3",
                      "https://testflight.apple.com/jo\nin/Ab12Cd34",
                      "https://testflight.apple.com/join/Ab12\tCd3",
                      "https://testflight.apple.com/join/Ab12Cd34%",
                      "https://testflight.apple.com%20/join/Ab12Cd34"] {
            XCTAssertNil(TFInvitation(input), input)
        }
    }

    #if canImport(TestFlightKit)
    private enum FixtureError: Error { case readFailed, writeFailed }

    private func stored(dsid: String = "1001", email: String = "one@example.invalid",
                        sessionID: String = "fixture-session-one", updatedAt: TimeInterval = 1) -> StoredTFSession {
        StoredTFSession(dsid: dsid, email: email, sessionID: sessionID, accountID: "fixture-account-\(dsid)",
                        baseHeaders: ["Fixture": "header"], storeFront: "143441",
                        updatedAt: Date(timeIntervalSince1970: updatedAt))
    }

    private func context(dsid: String = "1001") -> TFContext {
        TFContext(body: Data(), hardware20: Data(repeating: 0, count: 20), storefront: "143441",
                  headers: ["Fixture-Context": "header"], dsid: dsid)
    }

    func testMatchingDSIDCannotBypassEmailIdentity() {
        let one = stored()
        let two = stored(dsid: "2002", email: "two@example.invalid", updatedAt: 2)
        let map = ["1001": one, "2002": two]
        XCTAssertNil(TFSessionStore.matchingSession(in: map, dsid: "1001", email: "two@example.invalid"))
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "1001", email: "one@example.invalid"), one)
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "2002", email: "two@example.invalid"), two)
        XCTAssertNil(TFSessionStore.matchingSession(in: map, dsid: "9999", email: "one@example.invalid"))
    }

    func testMatchingNormalizesEmailAndWhitespaceWithoutCrossAccountFallback() {
        let one = stored(email: " One@Example.Invalid ")
        let map = ["1001": one]
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: " 1001\n", email: " ONE@example.INVALID\n"), one)
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "", email: " one@EXAMPLE.invalid "), one)
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "1001", email: ""), one)
        XCTAssertNil(TFSessionStore.matchingSession(in: map, dsid: "", email: " \n"))
        XCTAssertNil(TFSessionStore.matchingSession(in: map, dsid: "", email: "other@example.invalid"))
        XCTAssertNil(TFSessionStore.matchingSession(in: ["2002": one], dsid: "2002", email: one.email))
        XCTAssertNil(TFSessionStore.matchingSession(in: ["1001": stored(sessionID: "")], dsid: "1001", email: one.email))
    }

    func testEmailOnlyMatchingSelectsLatestSessionForThatEmail() {
        let older = stored(updatedAt: 1)
        let newer = stored(dsid: "1002", email: "ONE@EXAMPLE.INVALID", updatedAt: 3)
        let unrelated = stored(dsid: "2002", email: "other@example.invalid", updatedAt: 99)
        let map = ["1001": older, "1002": newer, "2002": unrelated]
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "", email: older.email), newer)
        XCTAssertEqual(TFSessionStore.matchingSession(in: map, dsid: "1001", email: older.email), older)
    }

    func testSaveReadFailureNeverWritesOrTreatsFailureAsEmptyMap() {
        var reads = 0
        var writes = 0
        let saved = TFSessionStore.save(session: TFSession(id: "fixture-session", dsid: "1001"),
            context: context(), email: "one@example.invalid", read: {
                reads += 1
                throw FixtureError.readFailed
            }, write: { _ in writes += 1 })
        XCTAssertFalse(saved)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 0)
    }

    func testSaveWriteFailureReturnsFalse() {
        var reads = 0
        var writes = 0
        let saved = TFSessionStore.save(session: TFSession(id: "fixture-session", dsid: "1001"),
            context: context(), email: "one@example.invalid", read: { reads += 1; return [:] }, write: { _ in
                writes += 1
                throw FixtureError.writeFailed
            })
        XCTAssertFalse(saved)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
    }

    func testSaveInvalidIdentityDoesNotReadOrWrite() {
        let cases: [(TFSession, TFContext, String)] = [
            (TFSession(id: "fixture", dsid: "2002"), context(), "one@example.invalid"),
            (TFSession(id: "fixture", dsid: ""), context(dsid: ""), "one@example.invalid"),
            (TFSession(id: "", dsid: "1001"), context(), "one@example.invalid"),
            (TFSession(id: "fixture", dsid: "1001"), context(), " \n")
        ]
        for (session, context, email) in cases {
            var reads = 0
            var writes = 0
            XCTAssertFalse(TFSessionStore.save(session: session, context: context, email: email,
                read: { reads += 1; return [:] }, write: { _ in writes += 1 }))
            XCTAssertEqual(reads, 0)
            XCTAssertEqual(writes, 0)
        }
    }

    func testSaveSuccessPreservesOtherAccountsAndUsesSessionHeaders() throws {
        let other = stored(dsid: "2002", email: "two@example.invalid")
        let old = stored(sessionID: "old-fixture")
        var result: [String: StoredTFSession]?
        var reads = 0
        var writes = 0
        let session = TFSession(id: "new-fixture", dsid: "1001", account: "fixture-account-new",
                                baseHeaders: ["Fixture-Session": "header"])
        XCTAssertTrue(TFSessionStore.save(session: session, context: context(), email: " ONE@Example.Invalid \n",
            read: { reads += 1; return ["1001": old, "2002": other] }, write: { writes += 1; result = $0 }))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
        let map = try XCTUnwrap(result)
        XCTAssertEqual(map.count, 2)
        XCTAssertEqual(map["2002"], other)
        let saved = try XCTUnwrap(map["1001"])
        XCTAssertEqual(saved.dsid, "1001")
        XCTAssertEqual(saved.email, "one@example.invalid")
        XCTAssertEqual(saved.sessionID, "new-fixture")
        XCTAssertEqual(saved.accountID, "fixture-account-new")
        XCTAssertEqual(saved.storeFront, "143441")
        XCTAssertEqual(saved.baseHeaders, ["Fixture-Session": "header"])
        XCTAssertGreaterThan(saved.updatedAt, old.updatedAt)
    }

    func testSaveEmptySessionHeadersUseContextHeaders() throws {
        var result: [String: StoredTFSession]?
        XCTAssertTrue(TFSessionStore.save(session: TFSession(id: "fixture", dsid: "1001"),
            context: context(), email: "one@example.invalid", read: { [:] }, write: { result = $0 }))
        XCTAssertEqual(try XCTUnwrap(result?["1001"]).baseHeaders, ["Fixture-Context": "header"])
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://fixture.invalid/invitation")!, statusCode: status,
                        httpVersion: nil, headerFields: nil)!
    }

    private var invitationRequest: URLRequest {
        var request = URLRequest(url: URL(string: "https://fixture.invalid/invitation")!)
        request.httpMethod = "POST"
        return request
    }

    // The public injected transport does not construct a session. Pass nil explicitly:
    // even evaluating the default cookieStorage would obtain the real shared cookie jar.
    @MainActor
    func testInvitationHTTP500WithRetryDisabledExecutesOnce() async throws {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        TFNet.mode = .auto
        TFNet.didBypassProxy = false
        var calls: [Bool] = []
        let (body, http) = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
            allowRetry: false, transport: { _, direct in
                calls.append(direct)
                return (Data("first-fixture".utf8), self.response(500))
            })
        XCTAssertEqual(calls, [false])
        XCTAssertEqual(http.statusCode, 500)
        XCTAssertEqual(body, Data("first-fixture".utf8))
        XCTAssertFalse(TFNet.didBypassProxy)
    }

    @MainActor
    func testInvitationTransportFailureWithRetryDisabledExecutesOnce() async {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        TFNet.mode = .auto
        TFNet.didBypassProxy = false
        var calls: [Bool] = []
        do {
            _ = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
                allowRetry: false, transport: { _, direct in
                    calls.append(direct)
                    throw URLError(.timedOut)
                })
            XCTFail("Expected the original transport error")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertEqual(calls, [false])
        XCTAssertFalse(TFNet.didBypassProxy)
    }

    @MainActor
    func testRetryEnabledHTTP500FallsBackDirectExactlyOnce() async throws {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        TFNet.mode = .auto
        TFNet.didBypassProxy = false
        var calls: [Bool] = []
        let (_, http) = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
            allowRetry: true, transport: { _, direct in
                calls.append(direct)
                return (Data(), self.response(direct ? 200 : 500))
            })
        XCTAssertEqual(calls, [false, true])
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertTrue(TFNet.didBypassProxy)
    }

    @MainActor
    func testRetryEnabledTransportFailureFallsBackDirectExactlyOnce() async throws {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        TFNet.mode = .auto
        TFNet.didBypassProxy = false
        var calls: [Bool] = []
        let (_, http) = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
            allowRetry: true, transport: { _, direct in
                calls.append(direct)
                if !direct { throw URLError(.cannotConnectToHost) }
                return (Data(), self.response(200))
            })
        XCTAssertEqual(calls, [false, true])
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertTrue(TFNet.didBypassProxy)
    }

    @MainActor
    func testCancellationNeverTriggersFallbackEvenWhenRetryEnabled() async {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        for error in [CancellationError() as Error, URLError(.cancelled) as Error] {
            TFNet.mode = .auto
            TFNet.didBypassProxy = false
            var calls = 0
            do {
                _ = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
                    allowRetry: true, transport: { _, _ in calls += 1; throw error })
                XCTFail("Expected cancellation")
            } catch { }
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(TFNet.didBypassProxy)
        }
    }

    @MainActor
    func testForcedRoutingAndHTTP404DoNotRetry() async throws {
        let oldMode = TFNet.mode
        let oldBypass = TFNet.didBypassProxy
        defer { TFNet.mode = oldMode; TFNet.didBypassProxy = oldBypass }
        for (mode, status, expectedDirect) in [(TFNetworkMode.direct, 500, true), (.proxy, 500, false), (.auto, 404, false)] {
            TFNet.mode = mode
            TFNet.didBypassProxy = false
            var calls: [Bool] = []
            let (_, http) = try await TFNet.data(for: invitationRequest, cookieStorage: nil, acceptCookies: false,
                allowRetry: true, transport: { _, direct in calls.append(direct); return (Data(), self.response(status)) })
            XCTAssertEqual(calls, [expectedDirect])
            XCTAssertEqual(http.statusCode, status)
            XCTAssertFalse(TFNet.didBypassProxy)
        }
    }
    #endif
}
