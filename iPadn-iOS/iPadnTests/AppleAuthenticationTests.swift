#if !AUTHENTICATION_NATIVE_TEST
import XCTest
@testable import iPadn

@MainActor
final class AppleAuthenticationTests: XCTestCase {
    /// Assertions below check the Chinese copy: pin the language instead of
    /// following whatever the simulator is set to. Set `locale:` on the
    /// formatting calls whose numbers or currency symbols are asserted.
    override func setUp() {
        super.setUp()
        AppText.locale = Locale(identifier: "zh-Hans")
    }

    private let endpoint = URL(string: "https://p99-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate/")!

    func testBagEndpointKeepsSelectedPodAndQuery() throws {
        let data = try HTTPClient.encodePlist(["urlBag": ["authenticateAccount":
            "https://p99-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate?x=1"]])
        let url = try AppleAuthentication.endpoint(from: data)
        XCTAssertEqual(url.host, "p99-buy.itunes.apple.com")
        XCTAssertEqual(url.path(percentEncoded: true), AppleAuthentication.path + "/")
        XCTAssertEqual(url.query, "x=1")
        XCTAssertEqual(AppleAuthentication.bagURL(guid: "AABBCCDDEEFF").query, "guid=AABBCCDDEEFF")
    }

    func testNativeBagEndpointsArePreservedWithoutRewritingPath() throws {
        for native in ["/auth/v1/native", "/auth/v1/native/", "/auth/v1/native/fast", "/auth/v1/native/fast/"] {
            let data = try HTTPClient.encodePlist(["authenticateAccount": "https://auth.itunes.apple.com" + native + "?pod=1"])
            let url = try AppleAuthentication.endpoint(from: data)
            XCTAssertEqual(url.host, "auth.itunes.apple.com")
            XCTAssertEqual(url.path(percentEncoded: true), native)
            XCTAssertEqual(url.query, "pod=1")
            XCTAssertTrue(AppleAuthentication.needsStoreProof(url))
            XCTAssertFalse(AppleAuthentication.needsStoreProof(url, method: "GET"))
        }
    }

    func testInvalidConfigurationAndCredentialDestinationsAreRejected() throws {
        for address in ["http://p99-buy.itunes.apple.com" + AppleAuthentication.path,
                        "https://p99-buy.itunes.apple.com.evil.example" + AppleAuthentication.path,
                        "https://user:password@buy.itunes.apple.com" + AppleAuthentication.path,
                        "https://buy.itunes.apple.com:8443" + AppleAuthentication.path,
                        "https://buy.itunes.apple.com" + AppleAuthentication.path + "#fragment",
                        "https://pd.itunes.apple.com" + AppleAuthentication.path,
                        "https://buy.itunes.apple.com" + AppleAuthentication.path + "//",
                        "https://buy.itunes.apple.com" + AppleAuthentication.path + "%2F",
                        "https://evil-buy.itunes.apple.com" + AppleAuthentication.path,
                        "https://auth.itunes.apple.com/auth/v1/otp/1.5/finish",
                        "https://auth.itunes.apple.com/auth/v1/native/extra",
                        "https://buy.itunes.apple.com/unrelated"] {
            let data = try HTTPClient.encodePlist(["urlBag": ["authenticateAccount": address]])
            XCTAssertThrowsError(try AppleAuthentication.endpoint(from: data), address)
        }
        for data in [Data(), Data("<html>unavailable</html>".utf8), try HTTPClient.encodePlist([:])] {
            XCTAssertThrowsError(try AppleAuthentication.endpoint(from: data))
        }
    }

    func testEmptyOrHTMLResponseRetriesSameSignedBody() async throws {
        for invalid in [Data(), Data("<!DOCTYPE html><html>temporary</html>".utf8)] {
            var requests = 0
            var pauses = 0
            let body = Data("signed payload".utf8)
            let headers = ["X-Apple-ActionSignature": "signature"]
            let valid = try HTTPClient.encodePlist(["accountInfo": ["appleId": "test@example.com"]])
            let result = try await AppleAuthentication.authenticate(endpoint: endpoint, body: body, headers: headers,
                send: { url, sentBody, sentHeaders in
                    requests += 1
                    XCTAssertEqual(url, self.endpoint)
                    XCTAssertEqual(sentBody, body)
                    XCTAssertEqual(sentHeaders, headers)
                    return (requests == 1 ? invalid : valid, HTTPURLResponse(url: url,
                        statusCode: requests == 1 && invalid.isEmpty ? 204 : 200, httpVersion: nil, headerFields: nil)!)
                }, pause: { pauses += 1 }, report: { _ in })
            XCTAssertNotNil(result.0["accountInfo"])
            XCTAssertEqual(requests, 2)
            XCTAssertEqual(pauses, 1)
        }
    }

    func testCredentialFailureAndChallengeAreNeverRetried() async throws {
        let responses: [[String: Any]] = [["failureType": "-5000"],
            ["customerMessage": "MZFinance.BadLogin.Configurator_message", "failureType": ""]]
        for raw in responses {
            var requests = 0
            let data = try HTTPClient.encodePlist(raw)
            let result = try await AppleAuthentication.authenticate(endpoint: endpoint, body: Data(), headers: [:],
                send: { url, _, _ in
                    requests += 1
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }, pause: { XCTFail("Must not repeat a valid Apple response") }, report: { _ in })
            XCTAssertEqual(requests, 1)
            XCTAssertNotNil(AppleLoginResponse.failure(result.0, submittedCode: false))
        }
    }

    func testRepeatedInvalidResponseIsBoundedAndDiagnosticsExcludeSecrets() async throws {
        var requests = 0
        var reports: [String] = []
        let secret = "test@example.com passwordToken=secret Cookie=secret"
        do {
            _ = try await AppleAuthentication.authenticate(endpoint: endpoint, body: Data(secret.utf8), headers: [:],
                send: { url, _, _ in
                    requests += 1
                    return (Data(("<html>" + secret + "</html>").utf8), HTTPURLResponse(url: url, statusCode: 200,
                        httpVersion: nil, headerFields: ["Set-Cookie": secret, "Content-Type": secret])!)
                }, pause: {}, report: { reports.append($0) })
            XCTFail("Invalid response must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("登录数据"))
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(reports.last?.contains("format=html") == true)
        XCTAssertFalse(reports.joined().contains(secret))
        XCTAssertFalse(AppleAuthentication.errorCode(NSError(domain: secret, code: 1)).contains(secret))
    }

    func testBinaryPlistIsAccepted() async throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["failureType": "2002"], format: .binary, options: 0)
        let result = try await AppleAuthentication.authenticate(endpoint: endpoint, body: Data(), headers: [:],
            send: { url, _, _ in
                (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, pause: { XCTFail("Valid binary plist must not retry") }, report: { _ in })
        XCTAssertEqual(result.0["failureType"] as? String, "2002")
    }

    func testOnlyTransientHTTPFailuresRetry() async throws {
        for status in [403, 404, 503, 429, 401] {
            var requests = 0
            do {
                _ = try await AppleAuthentication.authenticate(endpoint: endpoint, body: Data(), headers: [:],
                    send: { _, _, _ in requests += 1; throw HTTPStatusError(code: status) },
                    pause: {}, report: { _ in })
                XCTFail("HTTP failure must propagate")
            } catch let error as HTTPStatusError { XCTAssertEqual(error.code, status) }
            XCTAssertEqual(requests, [429, 401].contains(status) ? 1 : 2)
        }
    }

    func testCancellationDuringRetryStopsFurtherRequests() async throws {
        var requests = 0
        do {
            _ = try await AppleAuthentication.authenticate(endpoint: endpoint, body: Data(), headers: [:],
                send: { url, _, _ in
                    requests += 1
                    return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
                }, pause: { throw CancellationError() }, report: { _ in })
            XCTFail("Cancellation must propagate")
        } catch is CancellationError { }
        XCTAssertEqual(requests, 1)
    }

    func testStoreProofAllowlistAndProvisionReplay() async throws {
        let nativeAuth = URL(string: "https://auth.itunes.apple.com/auth/v1/native")!
        let dispatch = URL(string: "https://downloaddispatch.itunes.apple.com/WebObjects/DownloadDispatch.woa/wa/ent/download?guid=AABBCCDDEEFF")!
        let buyPod = URL(string: "https://p25-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
        let legacyAuth = URL(string: "https://p25-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate/")!
        let untrusted = URL(string: "https://evil-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!

        XCTAssertTrue(AppleAuthentication.needsStoreProof(nativeAuth))
        XCTAssertTrue(AppleAuthentication.needsStoreProof(dispatch))
        XCTAssertTrue(AppleAuthentication.needsStoreProof(buyPod))
        XCTAssertFalse(AppleAuthentication.needsStoreProof(legacyAuth))
        XCTAssertFalse(AppleAuthentication.needsStoreProof(untrusted))

        let challenge = Data("server-challenge".utf8).base64EncodedString()
        var callCount = 0
        var provisionedChallenges: [String] = []
        var resets = 0
        var otpCounter = 0
        let outcome = try await AppleAuthentication.withStoreProof(
            endpoint: nativeAuth,
            baseHeaders: ["X-Apple-ActionSignature": "sig-1"],
            loadProof: {
                otpCounter += 1
                return ["X-Apple-AMD": "otp-\(otpCounter)", "X-Apple-AMD-M": "mid-1"]
            },
            provisionProof: { received in
                provisionedChallenges.append(received)
                return ["X-Apple-AMD": "fresh-otp", "X-Apple-AMD-M": "fresh-mid"]
            },
            resetProof: { resets += 1 },
            execute: { headerProvider in
                callCount += 1
                let sentHeaders = try await headerProvider(nativeAuth)
                XCTAssertEqual(sentHeaders["X-Apple-ActionSignature"], "sig-1")
                if callCount == 1 {
                    XCTAssertEqual(sentHeaders["X-Apple-AMD"], "otp-1")
                    let resp = HTTPURLResponse(url: nativeAuth, statusCode: 200, httpVersion: nil,
                                               headerFields: ["X-Apple-AMD-Action": "RP"])!
                    return (["customerMessage": "AMD-Action::RP"], resp)
                }
                if callCount == 2 {
                    XCTAssertNil(sentHeaders["X-Apple-AMD"])
                    let resp = HTTPURLResponse(url: nativeAuth, statusCode: 200, httpVersion: nil,
                                               headerFields: ["X-Apple-AMD-Action": "SP", "X-Apple-AMD-Data": challenge])!
                    return (["customerMessage": "AMD-Action::SP"], resp)
                }
                XCTAssertEqual(sentHeaders["X-Apple-AMD"], "fresh-otp")
                XCTAssertEqual(sentHeaders["X-Apple-AMD-M"], "fresh-mid")
                let redirectedHeaders = try await headerProvider(nativeAuth)
                XCTAssertEqual(redirectedHeaders["X-Apple-AMD"], "otp-2")
                let resp = HTTPURLResponse(url: nativeAuth, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (["dsPersonId": "123456", "passwordToken": "tok"], resp)
            }
        )
        XCTAssertEqual(callCount, 3)
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(provisionedChallenges, [challenge])
        XCTAssertEqual(outcome.0["dsPersonId"] as? String, "123456")

        let malformedResp = HTTPURLResponse(url: nativeAuth, statusCode: 200, httpVersion: nil,
                                            headerFields: ["X-Apple-AMD-Action": "SP", "X-Apple-AMD-Data": "not base64!"])!
        XCTAssertEqual(AppleAuthentication.storeMachineAction(raw: [:], response: malformedResp), .invalidChallenge)
    }

    func testEmptyBodyChallengeAndCorruptStateSelfHealing() async throws {
        let nativeAuth = URL(string: "https://auth.itunes.apple.com/auth/v1/native")!
        let challenge = Data("empty-body-challenge".utf8).base64EncodedString()
        let validSuccess = try PropertyListSerialization.data(
            fromPropertyList: ["dsPersonId": "654321", "passwordToken": "tok-2"],
            format: .xml, options: 0
        )
        var pauses = 0
        var resets = 0
        var wireAttempt = 0
        var logs: [String] = []
        let (decoded, _) = try await AppleAuthentication.withStoreProof(
            endpoint: nativeAuth,
            baseHeaders: ["Content-Type": "application/x-apple-plist", "X-Apple-ActionSignature": "sig-2"],
            loadProof: {
                throw ToolError.message("corrupt state")
            },
            provisionProof: { received in
                XCTAssertEqual(received, challenge)
                XCTAssertEqual(resets, 1, "Corrupt loadProof must reset stored state before provisioning")
                return ["X-Apple-AMD": "prov-otp", "X-Apple-AMD-M": "prov-mid"]
            },
            resetProof: { resets += 1 },
            execute: { headerProvider in
                try await AppleAuthentication.authenticate(
                    endpoint: nativeAuth,
                    body: Data("signed".utf8),
                    makeHeaders: { try await headerProvider(nativeAuth) },
                    send: { url, _, sentHeaders in
                        wireAttempt += 1
                        if wireAttempt == 1 {
                            XCTAssertNil(sentHeaders["X-Apple-AMD"])
                            let challengeResp = HTTPURLResponse(
                                url: url, statusCode: 200, httpVersion: nil,
                                headerFields: ["X-Apple-AMD-Action": "SP", "X-Apple-AMD-Data": challenge]
                            )!
                            return (Data(), challengeResp)
                        }
                        XCTAssertEqual(sentHeaders["X-Apple-AMD"], "prov-otp")
                        XCTAssertEqual(sentHeaders["X-Apple-AMD-M"], "prov-mid")
                        let okResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                        return (validSuccess, okResp)
                    },
                    pause: { pauses += 1 },
                    report: { logs.append($0) }
                )
            }
        )
        XCTAssertEqual(pauses, 0, "Header-only SP challenge must not waste a sleep/retry before provisioning")
        XCTAssertEqual(wireAttempt, 2)
        XCTAssertEqual(decoded["dsPersonId"] as? String, "654321")

        do {
            _ = try await AppleAuthentication.withStoreProof(
                endpoint: nativeAuth,
                baseHeaders: [:],
                loadProof: { nil },
                provisionProof: { _ in ["X-Apple-AMD": "otp-a", "X-Apple-AMD-M": "mid-a"] },
                resetProof: {},
                execute: { _ in
                    let resp = HTTPURLResponse(
                        url: nativeAuth, statusCode: 200, httpVersion: nil,
                        headerFields: ["X-Apple-AMD-Action": "SP", "X-Apple-AMD-Data": challenge]
                    )!
                    return ([:], resp)
                }
            )
            XCTFail("Repeated SP challenge must throw device verification error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("设备验证未完成"))
        }
    }

    func testHTTPClientRedirectsNormalizationAndHeaderScoping() async throws {
        final class MockProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    let (response, data) = try Self.handler!(request)
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let client = HTTPClient(protocolClasses: [MockProtocol.self])
        let okPlist = try PropertyListSerialization.data(fromPropertyList: ["ok": "1"], format: .xml, options: 0)

        // 1. Bare buy-pod 301 redirect is normalized to trailing slash and strips X-Apple-AMD when leaving native auth.
        var seenAuthURLs: [String] = []
        var secondHopAMD: String?
        var secondHopSig: String?
        MockProtocol.handler = { req in
            let url = req.url!
            seenAuthURLs.append(url.absoluteString)
            if seenAuthURLs.count == 1 {
                let redirect = HTTPURLResponse(
                    url: url, statusCode: 301, httpVersion: nil,
                    headerFields: ["Location": "https://p25-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate?Pod=25"]
                )!
                return (redirect, Data())
            }
            secondHopAMD = req.value(forHTTPHeaderField: "X-Apple-AMD")
            secondHopSig = req.value(forHTTPHeaderField: "X-Apple-ActionSignature")
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, okPlist)
        }
        let (_, authResp) = try await client.request(
            URL(string: "https://auth.itunes.apple.com/auth/v1/native")!,
            method: "POST", body: Data("payload".utf8),
            headers: ["X-Apple-AMD": "otp-1", "X-Apple-AMD-M": "mid-1", "X-Apple-ActionSignature": "sig"],
            appleRedirects: true, authentication: true
        )
        XCTAssertEqual(authResp.url?.absoluteString, "https://p25-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate/?Pod=25")
        XCTAssertNil(secondHopAMD)
        XCTAssertEqual(secondHopSig, "sig")

        // 2. HTTP 303 on authentication POST is rejected.
        MockProtocol.handler = { req in
            let redirect = HTTPURLResponse(
                url: req.url!, statusCode: 303, httpVersion: nil,
                headerFields: ["Location": "https://auth.itunes.apple.com/auth/v1/native/?Pod=7"]
            )!
            return (redirect, Data())
        }
        do {
            _ = try await client.request(
                URL(string: "https://auth.itunes.apple.com/auth/v1/native")!,
                method: "POST", body: Data("payload".utf8),
                appleRedirects: true, authentication: true
            )
            XCTFail("303 redirect on authentication POST must fail")
        } catch {}

        // 3. DAAP purchase redirect preserves X-Token across *.itunes.apple.com pods.
        var daapSecondHopToken: String?
        var daapHop = 0
        MockProtocol.handler = { req in
            daapHop += 1
            if daapHop == 1 {
                let redirect = HTTPURLResponse(
                    url: req.url!, statusCode: 307, httpVersion: nil,
                    headerFields: ["Location": "https://p42-pd.itunes.apple.com/WebObjects/MZPurchaseDaap.woa/purchase/login"]
                )!
                return (redirect, Data())
            }
            daapSecondHopToken = req.value(forHTTPHeaderField: "X-Token")
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("ok".utf8))
        }
        _ = try await client.request(
            URL(string: "https://pd.itunes.apple.com/WebObjects/MZPurchaseDaap.woa/purchase/login")!,
            method: "POST", headers: ["X-Token": "keep-token"], appleRedirects: true
        )
        XCTAssertEqual(daapSecondHopToken, "keep-token")

        // 4. HTTPClient.plist returns empty dict on HTTP 200 header-only SP challenge instead of failing plist decode.
        let spChallenge = Data("spim".utf8).base64EncodedString()
        MockProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["X-Apple-AMD-Action": "SP", "X-Apple-AMD-Data": spChallenge]
            )!
            return (resp, Data())
        }
        let (emptyChallengeDict, challengeHTTPResp) = try await client.plist(
            URL(string: "https://downloaddispatch.itunes.apple.com/WebObjects/DownloadDispatch.woa/wa/ent/download")!,
            body: okPlist, headers: [:]
        )
        XCTAssertTrue(emptyChallengeDict.isEmpty)
        XCTAssertEqual(AppleAuthentication.storeMachineAction(raw: emptyChallengeDict, response: challengeHTTPResp), .provision(spChallenge))
    }

    func testAppleFailure5020AndSAPRuntimeErrorDiagnostics() throws {
        let failure5020 = try XCTUnwrap(HTTPClient.appleFailure([
            "failureType": "5020",
            "customerMessage": "Your Apple ID or password is incorrect."
        ]))
        let text5020 = failure5020.localizedDescription
        XCTAssertTrue(text5020.contains("密码或验证码"))
        XCTAssertFalse(text5020.contains("代码 5020"))
        XCTAssertFalse(text5020.contains("Your Apple ID"))

        let secret = "user@example.com secretPassword123"
        let jsCertErr = NSError(
            domain: "WKErrorDomain", code: 5,
            userInfo: ["WKJavaScriptExceptionMessage": "fetch SAP setup certificate failed: 503 \(secret)"]
        )
        let classified = SAPRuntimeError.classify(jsCertErr, stage: 1)
        let diag = AppleAuthentication.errorCode(classified)
        XCTAssertEqual(diag, "error=sap-cert-fetch; sap_stage=1")
        XCTAssertFalse(diag.contains(secret))

        let oomErr = NSError(
            domain: "WKErrorDomain", code: 5,
            userInfo: ["WKJavaScriptExceptionMessage": "RangeError: Out of memory \(secret)"]
        )
        XCTAssertEqual(AppleAuthentication.errorCode(SAPRuntimeError.classify(oomErr, stage: 2)), "error=sap-oom; sap_stage=2")
        XCTAssertEqual(AppleAuthentication.errorCode(SAPRuntimeError.webProcessTerminated), "error=sap-web-terminated")
        XCTAssertEqual(AppleAuthentication.errorCode(SAPRuntimeError.loadTimeout), "error=sap-load-timeout")
    }

    func testConcurrentAndDuplicate() throws { try AuthenticationLifecycleChecks.concurrentAndDuplicate() }
    func testLoginAndVerificationSerialize() throws { try AuthenticationLifecycleChecks.loginAndVerificationSerialize() }
    func testCancellationAndAccountSwitch() throws { try AuthenticationLifecycleChecks.cancellationAndAccountSwitch() }
    func testCancelOneIntentKeepsOthers() throws { try AuthenticationLifecycleChecks.cancelOneIntentKeepsOthers() }
    func testClosedPageRejectsLateResult() async throws { try await AuthenticationLifecycleChecks.closedPageRejectsLateResult() }
    func testNewerAttemptAndOtherBusinessAreIsolated() async throws { try await AuthenticationLifecycleChecks.newerAttemptAndOtherBusinessAreIsolated() }
    func testLiveResultsDeliverOnce() async throws { try await AuthenticationLifecycleChecks.liveResultsDeliverOnce() }
}
#endif

// These checks run unchanged in XCTest and the offline native executable.
import Foundation

@MainActor
private enum AuthenticationLifecycleChecks {
    struct Failure: Error { let message: String }
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    static func concurrentAndDuplicate() throws {
        let queue = AuthenticationPendingCoordinator()
        var retries: [String] = []
        queue.enqueue(kind: .verification, accountID: "A", operationID: "one") { retries.append("one") }
        let id = queue.current!.id
        queue.enqueue(kind: .verification, accountID: "A", operationID: "two") { retries.append("two") }
        queue.enqueue(kind: .verification, accountID: "A", operationID: "one") { retries.append("DUPLICATE") }
        try check(queue.current!.id == id, "Parallel intent replaced the sheet")
        try check(queue.succeed(sessionID: id, activeAccountID: "A"), "Expected success")
        try check(retries.isEmpty, "Success must wait for actual onDismiss")
        queue.dismissed(sessionID: id, activeAccountID: "A").forEach { $0() }
        queue.dismissed(sessionID: id, activeAccountID: "A").forEach { $0() }
        try check(Set(retries) == ["one", "two"] && retries.count == 2, "Lost or duplicated retry")
    }

    static func loginAndVerificationSerialize() throws {
        let queue = AuthenticationPendingCoordinator()
        var login = 0, verification = 0
        queue.enqueue(kind: .login, accountID: nil, operationID: "login1") { login += 1 }
        queue.enqueue(kind: .login, accountID: nil, operationID: "login2") { login += 1 }
        let first = queue.current!.id
        queue.enqueue(kind: .verification, accountID: "A", operationID: "verify") { verification += 1 }
        try check(queue.current!.kind == .login, "Presented two competing authentication sheets")
        queue.accountChanged(to: "A")
        try check(queue.succeed(sessionID: first, activeAccountID: "A"), "Initial login must adopt signed-in account")
        queue.dismissed(sessionID: first, activeAccountID: "A").forEach { $0() }
        try check(login == 2 && verification == 0, "Initial login lost concurrent work")
        let second = queue.current!.id
        try check(!queue.succeed(sessionID: first, activeAccountID: "A"), "Old callback accepted by new sheet")
        try check(queue.dismissed(sessionID: first, activeAccountID: "A").isEmpty, "Old dismissal consumed new sheet")
        try check(queue.current!.id == second, "Old dismissal removed new session")
        _ = queue.succeed(sessionID: second, activeAccountID: "A")
        queue.dismissed(sessionID: second, activeAccountID: "A").forEach { $0() }
        try check(verification == 1, "Next session lost its retry")
    }

    static func cancellationAndAccountSwitch() throws {
        for cancelExplicitly in [false, true] {
            let queue = AuthenticationPendingCoordinator()
            var ran = false
            queue.enqueue(kind: .verification, accountID: "A", operationID: "one") { ran = true }
            let id = queue.current!.id
            if cancelExplicitly { queue.cancel(sessionID: id) }
            queue.dismissed(sessionID: id, activeAccountID: "A").forEach { $0() }
            try check(!queue.succeed(sessionID: id, activeAccountID: "A") && !ran, "Cancelled sheet retried")
        }
        let queue = AuthenticationPendingCoordinator()
        var ran = false
        queue.enqueue(kind: .verification, accountID: "A", operationID: "one") { ran = true }
        let id = queue.current!.id
        queue.accountChanged(to: "B")
        queue.accountChanged(to: "A")
        try check(!queue.succeed(sessionID: id, activeAccountID: "A"), "A-B-A resurrected old intent")
        queue.dismissed(sessionID: id, activeAccountID: "A").forEach { $0() }
        try check(!ran, "Cross-account retry")
        queue.enqueue(kind: .login, accountID: nil, operationID: "initial") { ran = true }
        let login = queue.current!.id
        _ = queue.succeed(sessionID: login, activeAccountID: "A")
        queue.dismissed(sessionID: login, activeAccountID: "B").forEach { $0() }
        try check(!ran, "Account changed between success and dismissal")
    }

    static func cancelOneIntentKeepsOthers() throws {
        let queue = AuthenticationPendingCoordinator()
        var ran: [Int] = []
        queue.enqueue(kind: .verification, accountID: "A", operationID: 1) { ran.append(1) }
        queue.enqueue(kind: .verification, accountID: "A", operationID: 2) { ran.append(2) }
        queue.cancel(operationID: 1)
        let id = queue.current!.id
        _ = queue.succeed(sessionID: id, activeAccountID: "A")
        queue.dismissed(sessionID: id, activeAccountID: "A").forEach { $0() }
        try check(ran == [2], "Cancelling one download cancelled another")
    }

    /// Deliberately ignores Task cancellation, like a late service continuation.
    final class ServiceStub {
        var continuation: CheckedContinuation<Bool, Error>?
        func request() async throws -> Bool {
            try await withCheckedThrowingContinuation { continuation = $0 }
        }
        func started() async throws {
            for _ in 0..<10000 {
                if continuation != nil { return }
                await Task.yield()
            }
            throw Failure(message: "Request did not start")
        }
        func finish(_ result: Result<Bool, Error>) {
            continuation!.resume(with: result); continuation = nil
        }
    }

    static func closedPageRejectsLateResult() async throws {
        for result: Result<Bool, Error> in [.success(false), .success(true), .failure(Failure(message: "late error"))] {
            let attempt = VerificationAttempt(), service = ServiceStub()
            var delivered = false
            let task = attempt.start(operation: { try await service.request() }) { _ in delivered = true }
            try await service.started()
            attempt.cancel()
            service.finish(result)
            await task.value
            try check(!delivered, "Closed page delivered late success/error")
        }
        let attempt = VerificationAttempt()
        var delivered = false
        let task = attempt.start(operation: { false }) { _ in delivered = true }
        attempt.cancel()
        await task.value
        try check(!delivered, "Cancellation before task start was ignored")
    }

    static func newerAttemptAndOtherBusinessAreIsolated() async throws {
        let page = VerificationAttempt(), other = VerificationAttempt()
        let oldService = ServiceStub(), newService = ServiceStub(), otherService = ServiceStub()
        var oldResults = 0, newResults = 0, otherResults = 0
        let old = page.start(operation: { try await oldService.request() }) { _ in oldResults += 1 }
        try await oldService.started()
        let new = page.start(operation: { try await newService.request() }) { _ in newResults += 1 }
        let unrelated = other.start(operation: { try await otherService.request() }) { _ in otherResults += 1 }
        try await newService.started(); try await otherService.started()
        oldService.finish(.success(false)); await old.value
        page.cancel() // The stale task must not clear the newer task's handle.
        newService.finish(.success(false)); otherService.finish(.success(true))
        await new.value; await unrelated.value
        try check(oldResults == 0 && newResults == 0 && otherResults == 1, "Attempt cancellation escaped its owner")
    }

    static func liveResultsDeliverOnce() async throws {
        for value in [false, true] {
            let attempt = VerificationAttempt(), service = ServiceStub()
            var results: [Bool] = []
            let task = attempt.start(operation: { try await service.request() }) { result in
                if case .success(let value) = result { results.append(value) }
            }
            try await service.started()
            service.finish(.success(value)); await task.value
            try check(results == [value], "Live verification result was lost or duplicated")
        }
    }
}

#if AUTHENTICATION_NATIVE_TEST
@main
private struct AuthenticationNativeTests {
    @MainActor static func main() async throws {
        try AuthenticationLifecycleChecks.concurrentAndDuplicate()
        try AuthenticationLifecycleChecks.loginAndVerificationSerialize()
        try AuthenticationLifecycleChecks.cancellationAndAccountSwitch()
        try AuthenticationLifecycleChecks.cancelOneIntentKeepsOthers()
        try await AuthenticationLifecycleChecks.closedPageRejectsLateResult()
        try await AuthenticationLifecycleChecks.newerAttemptAndOtherBusinessAreIsolated()
        try await AuthenticationLifecycleChecks.liveResultsDeliverOnce()
        print("PASS: 7 production authentication lifecycle checks (offline continuation stubs)")
    }
}
#endif
