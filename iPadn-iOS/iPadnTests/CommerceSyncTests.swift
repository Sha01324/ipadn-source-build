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
  var timeout=CommerceSyncPolicy();timeout.timeout=0.30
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

private actor Core244Probe {
 var calls: [(Int, Int)] = []
 func record(_ year: Int, _ page: Int) { calls.append((year, page)) }
 func snapshot() -> [(Int, Int)] { calls }
}
private func core244Page(_ year: Int, _ number: Int, complete: Bool = false,
                         generation: String = "old", lines: Int = 1, sharedOrder: Bool = false) throws -> Data {
 let items: [[String: Any]] = (0..<lines).map {
  ["item-id": "\(year)-\(number)-\($0)", "item-name": "\(generation)-\(year)-\(number)-\($0)", "kind": "Subscription"]
 }
 return try JSONSerialization.data(withJSONObject: ["cookie":"RAW-RESPONSE-SECRET", "token":"RAW-TOKEN-SECRET",
  "data":["attributes":["is-complete":complete,"purchases":lines == 0 ? [] :
   [["order-id":sharedOrder ? "SHARED" : "\(year)-\(number)","items":items]]]]])
}
private func core244Directory() throws -> URL {
 let url = FileManager.default.temporaryDirectory.appendingPathComponent("core244-" + UUID().uuidString)
 try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
 return url
}
extension CommerceSyncTests {
 @MainActor func testCore244ChangedYearReplayAndSplitOrders() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let session = try CommerceSync.restoring(accountID: "A", policy: CommerceSyncPolicy(), directory: directory)
  _ = try await session.run(years:[2026,2025,2024], accountID:"A") { year, n in
   if year == 2026 && n == 2 { throw HTTPStatusError(code:503) }
   return try core244Page(year,n,complete:year != 2026, sharedOrder:true)
  }
  XCTAssertEqual(session.progress.lineCount,3)
  let restored = try CommerceSync.restoring(accountID:"A", policy:CommerceSyncPolicy(), directory:directory)
  let probe = Core244Probe()
  let failed = try await restored.run(years:[2026,2025,2024], accountID:"A") { year,n in
   await probe.record(year,n)
   if n == 2 { throw HTTPStatusError(code:503) }
   return try core244Page(year,n,generation:"new",sharedOrder:true)
  }
  XCTAssertEqual(failed.lineCount,3)
  XCTAssertTrue(failed.refreshingLatest)
  XCTAssertEqual(failed.pages,3)
  XCTAssertTrue(failed.invoices.flatMap(\.lines).allSatisfy { $0.name.hasPrefix("old") })
  let saved = try CommerceSync.savedInvoices(accountID:"A",directory:directory)
  XCTAssertEqual(saved.flatMap(\.lines).count,3)
  let resumed = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory)
  let done = try await resumed.run(years:[2026,2025,2024],accountID:"A") { year,n in
   await probe.record(year,n)
   return try core244Page(year,n,complete:n == 2,generation:"new",sharedOrder:true)
  }
  let calls = await probe.snapshot()
  XCTAssertTrue(calls.allSatisfy { $0.0 == 2026 })
  XCTAssertTrue(done.complete && !done.refreshingLatest)
  XCTAssertEqual(done.pages,4)
  XCTAssertEqual(done.lineCount,4)
  XCTAssertEqual(done.invoices.count,1)
  XCTAssertEqual(done.invoices.flatMap(\.lines).filter { $0.name.hasPrefix("old") }.count,2)
  XCTAssertEqual(done.invoices.flatMap(\.lines).filter { $0.name.hasPrefix("new") }.count,2)
  print("PASS core244 changed-year replay persisted; old visible until verified; cross-year shared order lines retained")
 }

 @MainActor func testCore244ExplicitRefreshAndVerificationFailure() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let sync = try CommerceSync.restoring(accountID:"refresh",policy:CommerceSyncPolicy(),directory:directory)
  _ = try await sync.run(years:[2024,2026,2025],accountID:"refresh") { year,n in
   try core244Page(year,n,complete:true,sharedOrder:true)
  }
  try sync.refreshLatest()
  XCTAssertEqual(sync.progress.lineCount,3)
  XCTAssertEqual(sync.progress.completedYears,2)
  XCTAssertEqual(sync.progress.pages,2)
  let probe = Core244Probe()
  let staged = try await sync.run(years:[2024,2026,2025],accountID:"refresh") { year,n in
   await probe.record(year,n)
   let calls = await probe.snapshot()
   if calls.count == 2 { throw HTTPStatusError(code:503) }
   return try core244Page(year,n,complete:true,generation:"new",sharedOrder:true)
  }
  XCTAssertFalse(staged.complete)
  XCTAssertEqual(staged.lineCount,3)
  XCTAssertTrue(staged.invoices.flatMap(\.lines).allSatisfy { $0.name.hasPrefix("old") })
  let resumed = try CommerceSync.restoring(accountID:"refresh",policy:CommerceSyncPolicy(),directory:directory)
  let done = try await resumed.run(years:[2024,2026,2025],accountID:"refresh") { year,n in
   XCTAssertEqual(year,2026); XCTAssertEqual(n,1)
   return try core244Page(year,n,complete:true,generation:"new",sharedOrder:true)
  }
  XCTAssertTrue(done.complete)
  XCTAssertEqual(done.pages,3)
  XCTAssertEqual(done.lineCount,3)
  XCTAssertEqual(done.invoices.flatMap(\.lines).filter { $0.name.hasPrefix("new") }.count,1)
  let calls = await probe.snapshot()
  XCTAssertTrue(calls.allSatisfy { $0.0 == 2026 })
  XCTAssertTrue(done.status.contains("非快照"))
  // Repeated refreshes replace the same year; counters never accumulate across generations.
  for _ in 0..<3 {
   try resumed.refreshLatest()
   let result = try await resumed.run(years:[2024,2026,2025],accountID:"refresh") { year,n in
    try core244Page(year,n,complete:true,generation:"new",sharedOrder:true)
   }
   XCTAssertTrue(result.complete); XCTAssertEqual(result.pages,3); XCTAssertEqual(result.lineCount,3)
  }
  print("PASS core244 explicit refresh uses maximum year only; failed verification survives restart; bounded page counts")
 }

 @MainActor func testCore244ChangedDuringVerificationRetainsOldAndRetries() async throws {
  let sync = CommerceSync()
  _ = try await sync.run(years:[2026,2025]) { year,n in try core244Page(year,n,complete:true) }
  try sync.refreshLatest()
  let probe = Core244Probe()
  let changed = try await sync.run(years:[2026,2025]) { year,n in
   await probe.record(year,n)
   let calls = await probe.snapshot()
   return try core244Page(year,n,complete:true,generation:calls.count == 1 ? "new":"changed-again")
  }
  XCTAssertEqual(changed.issues.first?.reason,.historyChanged)
  XCTAssertEqual(changed.lineCount,2)
  XCTAssertEqual(changed.pages,1)
  XCTAssertTrue(changed.invoices.flatMap(\.lines).allSatisfy { $0.name.hasPrefix("old") })
  let done = try await sync.run(years:[2026,2025]) { year,n in
   XCTAssertEqual(year,2026)
   return try core244Page(year,n,complete:true,generation:"stable")
  }
  XCTAssertTrue(done.complete); XCTAssertEqual(done.lineCount,2); XCTAssertEqual(done.pages,2)
  print("PASS core244 concurrent head mutation never promotes partial replacement, old rows retained and retry succeeds")
 }
}

extension CommerceSyncTests {
 @MainActor func testCore244PersistenceIsolationCorruptionAndConflict() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  let sync = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory)
  sync.ledgerCookie = "COOKIE-MEMORY-SECRET"; sync.ledgerPod = "POD-MEMORY-SECRET"
  _ = try await sync.run(years:[2026],accountID:"A") { year,n in
   if n == 2 { throw HTTPStatusError(code:503) }; return try core244Page(year,n)
  }
  let files = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
  XCTAssertEqual(files.count,1)
  let bytes = try Data(contentsOf:files[0])
  let envelope = try JSONSerialization.jsonObject(with:bytes) as! [String:Any]
  let payload = Data(base64Encoded:envelope["payload"] as! String)!
  let text = String(decoding:payload,as:UTF8.self)
  for secret in ["COOKIE-MEMORY-SECRET","POD-MEMORY-SECRET","RAW-RESPONSE-SECRET","RAW-TOKEN-SECRET","purchases","attributes"] {
   XCTAssertFalse(text.contains(secret))
  }
  let restored = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertNil(restored.ledgerCookie); XCTAssertNil(restored.ledgerPod)
  XCTAssertEqual(restored.progress.lineCount,1)
  XCTAssertTrue(restored.progress.isPersisted)
  let other = try CommerceSync.restoring(accountID:"B",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertEqual(other.progress.lineCount,0)
  XCTAssertTrue(try CommerceSync.savedInvoices(accountID:"B",directory:directory).isEmpty)
  _ = try await other.run(years:[2025],accountID:"B") { year,n in try core244Page(year,n,complete:true) }
  XCTAssertEqual(try CommerceSync.savedInvoices(accountID:"A",directory:directory).flatMap(\.lines).count,1)
  do {
   _ = try await restored.run(years:[2026],accountID:"B") { _,_ in preconditionFailure("account mismatch fetched") }
   preconditionFailure("account mismatch accepted")
  } catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.checkpointMismatch) }
  // A writer restored before another commit must not silently overwrite newer disk state.
  let stale = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory)
  _ = try await restored.run(years:[2026],accountID:"A") { year,n in try core244Page(year,n,complete:n == 2) }
  do { try stale.refreshLatest(); preconditionFailure("stale overwrite accepted") }
  catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.storageConflict) }
  XCTAssertEqual(try CommerceSync.savedInvoices(accountID:"A",directory:directory).flatMap(\.lines).count,2)
  // Invalidate only clears this session, not the account's persisted business history.
  restored.invalidate()
  XCTAssertEqual(try CommerceSync.savedInvoices(accountID:"A",directory:directory).flatMap(\.lines).count,2)
  // An interrupted sibling temp file cannot replace the last complete atomic checkpoint.
  let junk = directory.appendingPathComponent(".interrupted.tmp")
  try Data("partial".utf8).write(to:junk)
  let atomic = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertEqual(atomic.progress.lineCount,2)
  let original = try Data(contentsOf:files[0])
  try Data(original.prefix(original.count / 2)).write(to:files[0])
  do { _ = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory); preconditionFailure("corrupt reset silently") }
  catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.storageCorrupt) }
  do { _ = try CommerceSync.savedInvoices(accountID:"A",directory:directory); preconditionFailure("corrupt snapshot read") }
  catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.storageCorrupt) }
  XCTAssertEqual(try Data(contentsOf:files[0]),Data(original.prefix(original.count / 2)))
  // A syntactically valid payload mutation is rejected by the envelope checksum.
  var changedEnvelope = try JSONSerialization.jsonObject(with:original) as! [String:Any]
  let oldPayload = Data(base64Encoded:changedEnvelope["payload"] as! String)!
  var object = try JSONSerialization.jsonObject(with:oldPayload) as! [String:Any]
  object["revision"] = "tampered"
  changedEnvelope["payload"] = try JSONSerialization.data(withJSONObject:object).base64EncodedString()
  try JSONSerialization.data(withJSONObject:changedEnvelope).write(to:files[0])
  do { _ = try CommerceSync.restoring(accountID:"A",policy:CommerceSyncPolicy(),directory:directory); preconditionFailure("checksum ignored") }
  catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.storageCorrupt) }
  print("PASS core244 account isolation, hashed identity, memory-only credentials, atomic-temp interruption, corruption refusal, stale-writer conflict")
 }

 @MainActor func testCore244DiskFailureDoesNotCommitOrAdvancePage() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  let sync = try CommerceSync.restoring(accountID:"disk",policy:CommerceSyncPolicy(),directory:directory)
  _ = try await sync.run(years:[2026],accountID:"disk") { year,n in
   if n == 2 { throw HTTPStatusError(code:503) }; return try core244Page(year,n)
  }
  let url = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)[0]
  let businessBefore = try CommerceSync.savedInvoices(accountID:"disk",directory:directory)
  let backup = directory.appendingPathComponent("backup")
  let probe = Core244Probe()
  do {
   _ = try await sync.run(years:[2026],accountID:"disk") { year,n in
    await probe.record(year,n)
    if n == 2 {
     try FileManager.default.moveItem(at:url,to:backup)
     try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
    }
    return try core244Page(year,n,complete:n == 2)
   }
   preconditionFailure("disk failure swallowed")
  } catch let stop as CommerceSyncStop { XCTAssertEqual(stop,.persistenceFailed) }
  XCTAssertEqual(sync.progress.pages,1); XCTAssertEqual(sync.progress.lineCount,1)
  XCTAssertTrue(sync.progress.issues.contains { $0.reason == .persistenceFailed })
  try FileManager.default.removeItem(at:url)
  try FileManager.default.moveItem(at:backup,to:url)
  XCTAssertEqual(try CommerceSync.savedInvoices(accountID:"disk",directory:directory),businessBefore)
  let diskState = try CommerceSync.restoring(accountID:"disk",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertEqual(diskState.progress.pages,1) // dispatch revision may change, unconfirmed business/cursor must not
  let done = try await sync.run(years:[2026],accountID:"disk") { year,n in
   await probe.record(year,n)
   return try core244Page(year,n,complete:n == 2)
  }
  XCTAssertTrue(done.complete); XCTAssertEqual(done.pages,2); XCTAssertEqual(done.lineCount,2)
  let calls = await probe.snapshot()
  XCTAssertEqual(calls.filter { $0.1 == 2 }.count,2)
  print("PASS core244 disk failure throws and records issue; last atomic business/cursor survives and same page retries")
 }

 @MainActor func testCore244CancellationCommitsBeforeUIReport() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  let sync = try CommerceSync.restoring(accountID:"cancel",policy:CommerceSyncPolicy(),directory:directory)
  let probe = Core244Probe()
  let task = Task { @MainActor in
   try await sync.run(years:[2026],accountID:"cancel",report:{ p in
    if p.pages == 1 { await probe.record(0,0); try? await Task.sleep(nanoseconds:10_000_000_000) }
   }) { year,n in try core244Page(year,n) }
  }
  while (await probe.snapshot()).isEmpty { await Task.yield() }
  task.cancel()
  do { _ = try await task.value; preconditionFailure("cancel swallowed") } catch is CancellationError {}
  let restored = try CommerceSync.restoring(accountID:"cancel",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertEqual(restored.progress.pages,1); XCTAssertEqual(restored.progress.lineCount,1)
  let done = try await restored.run(years:[2026],accountID:"cancel") { year,n in
   XCTAssertTrue(n <= 2); return try core244Page(year,n,complete:n == 2)
  }
  XCTAssertTrue(done.complete); XCTAssertEqual(done.pages,2)
  try restored.refreshLatest()
  let replacementTask = Task { @MainActor in
   try await restored.run(years:[2026],accountID:"cancel") { year,n in
    if n == 2 { try await Task.sleep(nanoseconds:10_000_000_000) }
    return try core244Page(year,n,generation:"replacement")
   }
  }
  while restored.progress.pages == 0 { await Task.yield() }
  replacementTask.cancel()
  do { _ = try await replacementTask.value; preconditionFailure("refresh cancel swallowed") } catch is CancellationError {}
  let final = try CommerceSync.restoring(accountID:"cancel",policy:CommerceSyncPolicy(),directory:directory)
  XCTAssertEqual(final.progress.lineCount,2)
  XCTAssertTrue(final.progress.invoices.flatMap(\.lines).allSatisfy { $0.name.hasPrefix("old") })
  let replaced = try await final.run(years:[2026],accountID:"cancel") { year,n in
   try core244Page(year,n,complete:n == 2,generation:"replacement")
  }
  XCTAssertTrue(replaced.complete); XCTAssertEqual(replaced.lineCount,2)
  print("PASS core244 cancellation inside UI report cannot undo saved page; canceled refresh retains old rows and staging across restart")
 }
}

extension CommerceSyncTests {
 @MainActor func testCore2442000LinesAndFairnessRecoverFromDisk() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  var policy = CommerceSyncPolicy(); policy.timeout = 120; policy.concurrency = 1
  let years = Array((2008...2026).reversed())
  let probe = Core244Probe()
  var result = CommerceSyncProgress()
  for segment in 1...6 {
   let sync = try CommerceSync.restoring(accountID:"large",policy:policy,directory:directory)
   let limit = segment * 5
   result = try await sync.run(years:years,accountID:"large") { year,n in
    await probe.record(year,n)
    if year == 2026 && n > limit { throw HTTPStatusError(code:503) }
    return try core244Page(year,n,complete:year != 2026 || n == 20,lines:year == 2026 ? 100:0)
   }
   XCTAssertTrue(result.lineCount <= min(2000,segment * 500))
   let saved = try CommerceSync.savedInvoices(accountID:"large",directory:directory)
   XCTAssertEqual(saved.flatMap(\.lines).count,result.lineCount)
   if result.complete { break }
  }
  XCTAssertTrue(result.complete)
  XCTAssertEqual(result.lineCount,2000)
  XCTAssertEqual(Set(result.invoices.flatMap(\.lines).map(\.id)).count,2000)
  XCTAssertEqual(result.pages,38); XCTAssertEqual(result.completedYears,19)
  let calls = await probe.snapshot()
  for year in 2008...2025 { XCTAssertEqual(calls.filter { $0.0 == year }.count,1) }
  let finished = try CommerceSync.restoring(accountID:"large",policy:policy,directory:directory)
  let noWork = try await finished.run(years:years,accountID:"large") { _,_ in preconditionFailure("finished checkpoint fetched") }
  XCTAssertEqual(noWork.lineCount,2000)
  print("PASS core244 2000 unique lines with disk restore every segment, completed historical years fetched exactly once")

  // Gate on actual blocked requests, not on an iSH wall-clock slice.
  for concurrency in [1,3,6] {
   let dir = try core244Directory()
   defer { try? FileManager.default.removeItem(at:dir) }
   var fair = CommerceSyncPolicy(); fair.timeout = 120; fair.concurrency = concurrency
   let slow = Set(years.prefix(concurrency))
   var last = CommerceSyncProgress()
   for segment in 1...2 {
    let sync = try CommerceSync.restoring(accountID:"fair",policy:fair,directory:dir)
    let blocked = Core244Probe()
    let started = ProcessInfo.processInfo.systemUptime
    let task = Task { @MainActor in
     try await sync.run(years:years,accountID:"fair") { year,n in
      if slow.contains(year) && !(year == 2026 && n == 1) {
       await blocked.record(year,n)
       try await Task.sleep(nanoseconds:100_000_000_000)
      }
      return try core244Page(year,n,complete:year != 2026)
     }
    }
    while (await blocked.snapshot()).count < concurrency { await Task.yield() }
    task.cancel()
    do { _ = try await task.value; preconditionFailure("fairness cancellation swallowed") } catch is CancellationError {}
    last = sync.progress
    let all = await blocked.snapshot()
    print("FAIR c=\(concurrency) segment=\(segment) pages=\(last.pages) completed=\(last.completedYears) blocked=\(all) elapsed=\(ProcessInfo.processInfo.systemUptime-started)")
    XCTAssertTrue(all.allSatisfy { $0.1 == ($0.0 == 2026 ? 2:1) })
   }
   XCTAssertEqual(last.completedYears,years.count-concurrency)
  }
  print("PASS core244 fairness dispatch persists across process-style reconstruction even with canceled workers")
 }

 @MainActor func testCore244MalformedPageRepeatAndEmptyNeverAdvance() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  let sync = try CommerceSync.restoring(accountID:"malformed",policy:CommerceSyncPolicy(),directory:directory)
  let partial = try await sync.run(years:[2026],accountID:"malformed") { year,n in
   if n == 2 { return Data("{}".utf8) }; return try core244Page(year,n)
  }
  XCTAssertEqual(partial.pages,1)
  let restored = try CommerceSync.restoring(accountID:"malformed",policy:CommerceSyncPolicy(),directory:directory)
  let repeated = try await restored.run(years:[2026],accountID:"malformed") { year,_ in try core244Page(year,1) }
  XCTAssertEqual(repeated.pages,1); XCTAssertEqual(repeated.issues.first?.reason,.repeatedPage)
  let again = try CommerceSync.restoring(accountID:"malformed",policy:CommerceSyncPolicy(),directory:directory)
  let done = try await again.run(years:[2026],accountID:"malformed") { year,n in
   XCTAssertTrue(n <= 2); return try core244Page(year,n,complete:n == 2)
  }
  XCTAssertTrue(done.complete); XCTAssertEqual(done.pages,2)
  var policy = CommerceSyncPolicy(); policy.timeout = 120
  let start = ProcessInfo.processInfo.systemUptime
  let empty = try await CommerceSync(policy:policy).run(years:[]) { _,_ in preconditionFailure("empty fetched") }
  XCTAssertTrue(empty.complete && empty.pages == 0)
  XCTAssertTrue(ProcessInfo.processInfo.systemUptime-start < 1)
  print("PASS core244 disk repeat detector and parse failure leave cursor unchanged; empty queue skips 120-second race")
 }
}

extension CommerceSyncTests {
 @MainActor func testCore244RealTimeoutPersistsAndRestoresSameCursor() async throws {
  let directory = try core244Directory()
  defer { try? FileManager.default.removeItem(at:directory) }
  var policy = CommerceSyncPolicy(); policy.timeout = 1.0
  let sync = try CommerceSync.restoring(accountID:"timeout",policy:policy,directory:directory)
  let probe = Core244Probe()
  let started = ProcessInfo.processInfo.systemUptime
  let partial = try await sync.run(years:[2026],accountID:"timeout") { year,n in
   await probe.record(year,n)
   if n == 2 { try await Task.sleep(nanoseconds:100_000_000_000) }
   return try core244Page(year,n)
  }
  print("TIMEOUT pages=\(partial.pages) completed=\(partial.completedYears) elapsed=\(ProcessInfo.processInfo.systemUptime-started)")
  XCTAssertEqual(partial.pages,1); XCTAssertEqual(partial.lineCount,1)
  XCTAssertTrue(partial.issues.contains { $0.reason == .timeout })
  let restored = try CommerceSync.restoring(accountID:"timeout",policy:policy,directory:directory)
  XCTAssertEqual(restored.progress.pages,1)
  let done = try await restored.run(years:[2026],accountID:"timeout") { year,n in
   await probe.record(year,n)
   XCTAssertTrue(n <= 2)
   return try core244Page(year,n,complete:n == 2)
  }
  XCTAssertTrue(done.complete); XCTAssertEqual(done.pages,2); XCTAssertEqual(done.lineCount,2)
  let calls = await probe.snapshot()
  XCTAssertEqual(calls.filter { $0.1 == 2 }.count,2)
  print("PASS core244 actual timeout saves confirmed business/cursor and restores same unconfirmed page")
 }
}
