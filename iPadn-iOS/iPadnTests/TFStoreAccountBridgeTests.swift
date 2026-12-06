import Foundation
import XCTest
import TestFlightKit
@testable import iPadn

final class TFStoreAccountBridgeTests: XCTestCase {
    private let proof = ["X-Apple-AMD-M": "fixture-proof", "X-Apple-AMD": "fixture-amd"]

    private func account(cookie: String = "X-Dsid=1001; mz_at0-1001=fixture-cookie; extra=drop") -> AppleAccount {
        AppleAccount(id: "one@example.invalid", name: "Fixture", password: "must-not-copy-password",
                     cookie: cookie, dsid: "1001", passwordToken: "fixture-token",
                     storeFront: "143441-1", fullStoreFront: "143441-1,29")
    }
    private func snapshot(_ account: AppleAccount? = nil, guid: String = "AABBCCDDEEFF") -> TFStoreAccountBridge.Snapshot {
        .init(account: account ?? self.account(), guid: guid)
    }
    private func context(_ value: TFStoreAccountBridge.Snapshot? = nil,
                         email: String = "one@example.invalid", dsid: String = "1001",
                         cookies: [String: String]? = nil) throws -> TFContext {
        try TFStoreAccountBridge.context(snapshot: value ?? snapshot(), expectedEmail: email,
            expectedDSID: dsid, proof: proof, cookies: cookies, hardware20: Data(repeating: 7, count: 20))
    }

    func testRealAccountFieldsBuildAuthenticateBodyWithoutPassword() throws {
        let ctx = try context(email: " ONE@EXAMPLE.INVALID ")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: ctx.body) as? [String: Any])
        XCTAssertEqual((body["dsId"] as? NSNumber)?.int64Value, 1001)
        XCTAssertEqual(body["deviceVendorId"] as? String, String(repeating: "07", count: 16))
        XCTAssertEqual(body["storeFrontIdentifier"] as? String, "143441-1")
        XCTAssertEqual(ctx.headers["X-Token"], "fixture-token")
        XCTAssertEqual(ctx.headers["X-Apple-AMD-M"], "fixture-proof")
        XCTAssertEqual(ctx.headers["X-Apple-AMD"], "fixture-amd")
        XCTAssertEqual(ctx.headers["X-Apple-TestFlight-iOS"], "1")
        XCTAssertEqual(ctx.headers["X-Apple-Store-Front"], "143441-1,29")
        XCTAssertNil(ctx.storeCookies["extra"])
        XCTAssertFalse(String(decoding: ctx.body, as: UTF8.self).contains("must-not-copy-password"))
        XCTAssertFalse(String(describing: Mirror(reflecting: snapshot()).children.map { $0.label ?? "" }).contains("\"password\""))
    }

    func testPartialAppStoreCookiesDoNotRequireMacTenCookieJar() throws {
        XCTAssertEqual(try context().storeCookies.count, 2)
        let ctx = try context(snapshot(account(cookie: "mz_at_ssl-1001=value=with=equals")))
        XCTAssertEqual(ctx.storeCookies["mz_at_ssl-1001"], "value=with=equals")
        XCTAssertEqual(ctx.storeCookies["X-Dsid"], "1001")
    }

    func testExistingTFSnapshotIsPreferredWithoutMergingStoreCookies() throws {
        let ctx = try context(cookies: ["X-Dsid": "1001", "mz_at_ssl-1001": "tf-cookie"])
        XCTAssertEqual(ctx.storeCookies["mz_at_ssl-1001"], "tf-cookie")
        XCTAssertNil(ctx.storeCookies["mz_at0-1001"])
    }

    func testCrossEmailOrDSIDIsRejected() {
        XCTAssertThrowsError(try context(email: "two@example.invalid")) {
            XCTAssertEqual($0 as? TFStoreAccountBridge.Failure, .accountMismatch)
        }
        XCTAssertThrowsError(try context(dsid: "2002"))
        XCTAssertThrowsError(try context(cookies: ["X-Dsid": "2002", "mz_at_ssl-1001": "fixture"]))
        XCTAssertThrowsError(try context(cookies: ["X-Dsid": "1001", "mz_at_ssl-2002": "foreign"]))
    }

    func testMissingTokenCookieGUIDOrProofIsRejected() throws {
        var value = account()
        value.passwordToken = ""
        XCTAssertThrowsError(try context(snapshot(value)))
        XCTAssertThrowsError(try context(snapshot(account(cookie: "X-Dsid=1001"))))
        XCTAssertThrowsError(try context(snapshot(guid: "not-a-guid")))
        XCTAssertThrowsError(try TFStoreAccountBridge.context(snapshot: snapshot(), expectedEmail: "one@example.invalid",
                                                            expectedDSID: "1001", proof: [:]))
    }

    func testConflictingDuplicateCookiesAreRejected() {
        XCTAssertThrowsError(try context(snapshot(account(cookie: "mz_at0-1001=one; mz_at0-1001=two"))))
    }

    func testProofAndAuthenticateAreCalledOnceOnSuccess() async throws {
        var proofs = 0
        var requests = 0
        let result = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
            loadProof: { proofs += 1; return self.proof }, authenticate: { ctx in
                requests += 1
                return TFSession(id: "fixture-session", dsid: ctx.dsid, account: "fixture-account", baseHeaders: ctx.headers)
            })
        XCTAssertEqual(proofs, 1)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(result.1.dsid, "1001")
    }

    func testExpiredTFSnapshotTriesDistinctStoreCookiesExactlyOnce() async throws {
        var requests = 0
        let result = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
            cookies: ["mz_at_ssl-1001": "old-tf"], loadProof: { self.proof }, authenticate: { ctx in
                requests += 1
                if requests == 1 { throw TFError.http(status: 401, path: "fixture", body: "fixture") }
                XCTAssertEqual(ctx.storeCookies["mz_at0-1001"], "fixture-cookie")
                return TFSession(id: "fixture-session", dsid: "1001")
            })
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(result.0.storeCookies["mz_at0-1001"], "fixture-cookie")
    }

    func testInvalidStoreCredentialsDoNotLoop() async {
        var requests = 0
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                loadProof: { self.proof }, authenticate: { _ in
                    requests += 1
                    throw TFError.http(status: 401, path: "fixture", body: "fixture")
                })
            XCTFail("Invalid credentials must fail")
        } catch { XCTAssertTrue(TFStoreAccountBridge.requiresReauthentication(error)) }
        XCTAssertEqual(requests, 1)
    }

    func testNetworkFailureDoesNotRetryOrRequestPasswordLogin() async {
        var requests = 0
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                cookies: ["mz_at_ssl-1001": "old-tf"], loadProof: { self.proof }, authenticate: { _ in
                    requests += 1
                    throw URLError(.timedOut)
                })
            XCTFail("Transport must fail")
        } catch { XCTAssertFalse(TFStoreAccountBridge.requiresReauthentication(error)) }
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(TFStoreAccountBridge.requiresReauthentication(TFError.http(status: 503, path: "fixture", body: "fixture")))
    }

    func testCrossAccountResponseIsRejected() async {
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                loadProof: { self.proof }, authenticate: { _ in TFSession(id: "fixture-session", dsid: "2002") })
            XCTFail("Cross-account response must be rejected")
        } catch { XCTAssertEqual(error as? TFStoreAccountBridge.Failure, .accountMismatch) }
    }

    func testCrossAccountInputNeverAuthenticates() async {
        var requests = 0
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "two@example.invalid", expectedDSID: "1001",
                loadProof: { self.proof }, authenticate: { _ in
                    requests += 1
                    return TFSession(id: "fixture-session", dsid: "1001")
                })
            XCTFail("Cross-account input must be rejected")
        } catch { XCTAssertEqual(error as? TFStoreAccountBridge.Failure, .accountMismatch) }
        XCTAssertEqual(requests, 0)
    }

    func testSameCookieSetIsNeverReplayedAsFallback() async {
        var requests = 0
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                cookies: ["X-Dsid": "1001", "mz_at0-1001": "fixture-cookie"], loadProof: { self.proof }, authenticate: { _ in
                    requests += 1
                    throw TFError.http(status: 401, path: "fixture", body: "fixture")
                })
            XCTFail("Expected rejection")
        } catch { XCTAssertTrue(TFStoreAccountBridge.requiresReauthentication(error)) }
        XCTAssertEqual(requests, 1)
    }

    func testBothCredentialSetsExpiredAreBoundedToTwoHandshakes() async {
        var requests = 0
        do {
            _ = try await TFStoreAccountBridge.connect(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                cookies: ["mz_at_ssl-1001": "old-tf"], loadProof: { self.proof }, authenticate: { _ in
                    requests += 1
                    throw TFError.http(status: 403, path: "fixture", body: "fixture")
                })
            XCTFail("Expected rejection")
        } catch { XCTAssertTrue(TFStoreAccountBridge.requiresReauthentication(error)) }
        XCTAssertEqual(requests, 2)
    }

    func testControlCharactersInHeadersAndSnapshotsAreRejected() {
        var value = account()
        value.passwordToken = "fixture\r\ninjected: value"
        XCTAssertThrowsError(try context(snapshot(value)))
        XCTAssertThrowsError(try context(cookies: ["mz_at0-1001": "fixture\r\ninjected"]))
        for lineBreak in ["\r", "\n", "\r\n", "\n\r"] {
            var tokenAccount = account()
            tokenAccount.passwordToken = "fixture" + lineBreak + "injected"
            XCTAssertThrowsError(try context(snapshot(tokenAccount)))
            XCTAssertThrowsError(try context(cookies: ["mz_at0-1001": "fixture" + lineBreak + "injected"]))
            XCTAssertThrowsError(try context(cookies: ["mz_at0-1001": "safe", "ignored" + lineBreak + "name": "value"]))
            for raw in ["mz_at0-1001=fixture" + lineBreak, lineBreak + "mz_at0-1001=fixture",
                        "mz_at0-1001=fixture" + lineBreak + "injected"] {
                XCTAssertThrowsError(try context(snapshot(account(cookie: raw))))
            }
            var headers = proof
            headers["X-Apple-AMD-M"] = "fixture" + lineBreak + "injected"
            XCTAssertThrowsError(try TFStoreAccountBridge.context(snapshot: snapshot(), expectedEmail: "one@example.invalid",
                expectedDSID: "1001", proof: headers, hardware20: Data(repeating: 7, count: 20)))
            headers = proof
            headers["X-Apple-AMD"] = "fixture" + lineBreak + "injected"
            XCTAssertThrowsError(try TFStoreAccountBridge.context(snapshot: snapshot(), expectedEmail: "one@example.invalid",
                expectedDSID: "1001", proof: headers, hardware20: Data(repeating: 7, count: 20)))
        }
    }

    func testBridgeSessionPersistsExactAcceptedCookiesWithoutPassword() throws {
        let ctx = try context(cookies: ["X-Dsid": "1001", "mz_at_ssl-1001": "accepted-tf-cookie"])
        let session = TFSession(id: "fixture-session", dsid: "1001", baseHeaders: ctx.headers)
        var saved: [String: StoredTFSession] = [:]
        XCTAssertTrue(TFSessionStore.save(session: session, context: ctx, email: "one@example.invalid", read: { [:] }, write: { saved = $0 }))
        let stored = try XCTUnwrap(saved["1001"])
        XCTAssertEqual(stored.bridgeCookies, ctx.storeCookies)
        let encoded = try JSONEncoder().encode(stored)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("must-not-copy-password"))
        let decoded = try JSONDecoder().decode(StoredTFSession.self, from: encoded)
        let rebuilt = try TFStoreAccountBridge.context(snapshot: snapshot(), expectedEmail: "one@example.invalid", expectedDSID: "1001",
                                                       proof: decoded.baseHeaders, cookies: decoded.bridgeCookies)
        XCTAssertEqual(rebuilt.storeCookies, ctx.storeCookies)
    }

    func testLegacyStoredTFSessionStillDecodesWithoutBridgeCookies() throws {
        let stored = StoredTFSession(dsid: "1001", email: "one@example.invalid", sessionID: "fixture-session", accountID: "fixture-account",
                                     baseHeaders: [:], storeFront: "143441-1,29", updatedAt: Date())
        let encoded = try JSONEncoder().encode(stored)
        let decoded = try JSONDecoder().decode(StoredTFSession.self, from: encoded)
        XCTAssertNil(decoded.bridgeCookies)
        XCTAssertEqual(decoded.sessionID, stored.sessionID)
    }

    private actor Suspension {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func wait(ready: @Sendable () -> Void) async {
            if released { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                ready()
            }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    func testCancelDuringProofRejectsLateCompletionWithoutAuthenticate() async {
        let gate = Suspension()
        let ready = expectation(description: "proof suspended")
        let value = snapshot()
        let headers = proof
        let task = Task {
            try await TFStoreAccountBridge.connect(snapshot: value, expectedEmail: "one@example.invalid", expectedDSID: "1001",
                loadProof: { await gate.wait { ready.fulfill() }; return headers }, authenticate: { _ in
                    XCTFail("Cancelled proof must never authenticate")
                    return TFSession(id: "late-session", dsid: "1001")
                })
        }
        await fulfillment(of: [ready], timeout: 3)
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("Late completion must be discarded") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCancelDuringAuthenticateRejectsLateSessionAfterNewRun() async throws {
        let gate = Suspension()
        let ready = expectation(description: "authenticate suspended")
        let value = snapshot()
        let headers = proof
        let oldRun = Task {
            try await TFStoreAccountBridge.connect(snapshot: value, expectedEmail: "one@example.invalid", expectedDSID: "1001",
                loadProof: { headers }, authenticate: { _ in
                    await gate.wait { ready.fulfill() }
                    return TFSession(id: "old-late-session", dsid: "1001")
                })
        }
        await fulfillment(of: [ready], timeout: 3)
        oldRun.cancel()
        let current = try await TFStoreAccountBridge.connect(snapshot: value, expectedEmail: "one@example.invalid", expectedDSID: "1001",
            loadProof: { headers }, authenticate: { _ in TFSession(id: "new-session", dsid: "1001") })
        await gate.release()
        do { _ = try await oldRun.value; XCTFail("Old run must not return a session") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(current.1.id, "new-session")
    }
}
