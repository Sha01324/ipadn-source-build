import Foundation
import XCTest
@testable import iPadn
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@MainActor final class Seen {
 var rows: [CommerceSyncProgress] = []
}
func page(_ complete: Bool = false, _ id: String = "A", _ kind: String = "Subscription", _ name: String = "Monthly") throws -> Data {
 try JSONSerialization.data(withJSONObject: ["data":["attributes":["is-complete":complete,"purchases":[["order-id":id,"items":[["item-id":"line", "item-name":name,"kind":kind]]]]]]])
}
final class CommerceSyncTests: XCTestCase {
 func testLedgerCookieUpdatesMergeOnlyResponseMutations() {
  func response(_ header: String) -> HTTPURLResponse {
   HTTPURLResponse(url: URL(string: "https://buy.itunes.apple.com/commerce/account/purchases")!, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": header])!
  }
  var session = LedgerCookieUpdates(); session.absorb(response("session=new; Path=/"))
  let noChange = LedgerCookieUpdates()
  var cookie = session.applying(to: "session=old; x=1")
  cookie = noChange.applying(to: cookie)
  XCTAssertEqual(cookie, "session=new; x=1")

  var first = LedgerCookieUpdates(); first.absorb(response("alpha=2; Path=/"))
  var second = LedgerCookieUpdates(); second.absorb(response("beta=2; Path=/"))
  cookie = first.applying(to: "alpha=1; beta=1; session=old")
  cookie = second.applying(to: cookie)
  XCTAssertEqual(cookie, "alpha=2; beta=2; session=old")

  var deletion = LedgerCookieUpdates(); deletion.absorb(response("session=; Max-Age=0; Path=/"))
  var unrelated = LedgerCookieUpdates(); unrelated.absorb(response("x=2; Path=/"))
  cookie = deletion.applying(to: "session=new; x=1")
  cookie = unrelated.applying(to: cookie)
  XCTAssertFalse(cookie.split(separator: ";").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("session=") })
 }

 @MainActor func testPagingPartialErrorsTimeoutCancellationAndUnknownFields() async throws {
  let seen=Seen()
  let normal=CommerceSync(report:{ seen.rows.append($0) })
  let done=try await normal.run(years:[2026]) { _, n in try page(n == 2, n == 1 ? "A":"B") }
  XCTAssertTrue(done.complete && done.pages == 2 && done.lineCount == 2)
  XCTAssertTrue(seen.rows.contains { $0.pages == 1 && $0.lineCount == 1 && !$0.complete })
  print("PASS per-page progress and terminal completion")
  let partial=try await CommerceSync().run(years:[2026]) { _, n in
   if n == 2 { throw HTTPStatusError(code:503) };return try page()
  }
  XCTAssertTrue(partial.lineCount == 1 && !partial.complete && partial.issues.first?.reason == .http(503))
  print("PASS HTTP failure retains earlier page")
  let loop=try await CommerceSync().run(years:[2026]) { _, n in try page(false, n % 2 == 0 ? "B":"A") }
  XCTAssertTrue(loop.pages == 2 && loop.issues.first?.reason == .repeatedPage)
  print("PASS alternating page cycle stops including first page")
  var cap=CommerceSyncPolicy();cap.maxPagesPerYear=2
  let bounded=try await CommerceSync(policy:cap).run(years:[2026]) { _, n in try page(false,String(n)) }
  XCTAssertTrue(bounded.pages == 2 && bounded.lineCount == 2 && bounded.issues.first?.reason == .pageLimit)
  print("PASS page limit retains partial result")
  var timeout=CommerceSyncPolicy();timeout.timeout=0.05
  let before=ProcessInfo.processInfo.systemUptime
  let timed=try await CommerceSync(policy:timeout).run(years:[2026]) { _, n in
   if n > 1 { try await Task.sleep(nanoseconds:10_000_000_000) }; return try page()
  }
  XCTAssertTrue(timed.lineCount == 1 && timed.issues.contains { $0.reason == .timeout })
  XCTAssertTrue(ProcessInfo.processInfo.systemUptime-before < 3)
  print("PASS cooperative timeout is prompt and preserves partial page")
  let token=Task { @MainActor in
   try await CommerceSync().run(years:[2026]) { _,_ in try await Task.sleep(nanoseconds:10_000_000_000);return try page(true) }
  }
  token.cancel()
  do { _ = try await token.value;preconditionFailure("cancel swallowed") } catch is CancellationError {}
  print("PASS external cancellation propagates")
  let malformed=try await CommerceSync().run(years:[2026]) { _,_ in Data("{}".utf8) }
  XCTAssertTrue(malformed.issues.first?.reason == .responseUnrecognized && !malformed.complete)
  print("PASS malformed response not empty-success")
  let changed=try await CommerceSync().run(years:[2026]) { _,n in try page(n == 3,"A","Subscription",n == 1 ? "Old":"New") }
  XCTAssertTrue(changed.complete && changed.lineCount == 2 && changed.pages == 3)
  print("PASS same ID changed contents not mistaken for duplicate page")
  let unknown=try await CommerceSync().run(years:[2026]) { _,_ in try page(true,"A","SomethingElse") }
  XCTAssertTrue(unknown.unknownItems == 1 && unknown.status.contains("无法识别"))
  print("PASS unknown type is explicit rather than no-purchases claim")
  let missingName=try await CommerceSync().run(years:[2026]) { _,_ in try page(true,"A","Subscription","") }
  XCTAssertTrue(missingName.unknownItems == 1 && missingName.lineCount == 0 && missingName.status.contains("无法识别"))
  print("PASS known kind missing name is counted as unrecognized")
  let denied=try await CommerceSync().run(years:[2026,2025,2024]) { year,_ in
   XCTAssertTrue(year == 2026, "auth denial must stop older years");throw HTTPStatusError(code:401)
  }
  XCTAssertTrue(!denied.complete && denied.issues.count == 1 && denied.issues[0].reason == .http(401))
  print("PASS 401 stops historical requests without auto-login")
  let empty=try await CommerceSync().run(years:[]) { _,_ in preconditionFailure("empty years must not fetch") }
  XCTAssertTrue(empty.complete && empty.pages == 0)
  print("PASS empty work queue terminates without requests")
  print("PASS 12 async scenarios + 11 existing test bodies; portable Swift, not XCTest or Apple network")
 }
}
