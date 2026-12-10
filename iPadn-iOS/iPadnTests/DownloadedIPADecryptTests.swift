import Foundation
import XCTest
import ZIPFoundation
@testable import iPadn

final class DownloadedIPADecryptTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("downloaded-decrypt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor private func finish(_ service: FairPlayService) async {
        for _ in 0..<300 {
            if !service.isRunning { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        service.cancel()
        XCTFail("Injected worker did not finish within 3 seconds")
    }

    @MainActor func testNewOutputPreservesInputAndRecordsContext() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("authorized.ipa")
        let original = Data("original fixture".utf8)
        try original.write(to: source)
        let outputDirectory = root.appendingPathComponent("Decrypted")
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let output = outputDirectory.appendingPathComponent("authorized-decrypted-unique.ipa")
        let records = DecryptRecordStore(directory: root)
        let jobID = UUID()
        let service = FairPlayService(records: records) { input, cancelled, report, _ in
            XCTAssertEqual(input, source)
            XCTAssertFalse(cancelled())
            report(FairPlayProgress(phase: "正在解密", fraction: 0.5, detail: "fixture"))
            try Data("injected plaintext fixture; not a real decrypted IPA".utf8).write(to: output)
            let verification = FairPlayVerification(files: [], machOCount: 1, encryptedRemaining: 0, failures: [], totalBytes: 1)
            return FairPlayDecryptor.Outcome(outputURL: output, decrypted: 1, plain: 0, failed: 0,
                machO: 1, elapsed: 0.01, partial: false, verification: verification)
        }
        service.start(source: source, displayName: "Authorized", appName: "Fixture", jobID: jobID)
        await finish(service)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertNotEqual(service.resultURL, source)
        XCTAssertEqual(service.resultURL, output)
        XCTAssertEqual(service.phase, .finished)
        let record = try XCTUnwrap(records.records.first)
        XCTAssertEqual(record.sourceJobID, jobID)
        XCTAssertEqual(record.sourcePath, FairPlayEnvironment.sourceKey(source))
        XCTAssertEqual(record.appName, "Fixture")
        XCTAssertEqual(record.outputName, output.lastPathComponent)
        XCTAssertEqual(record.counts.decrypted, 1)
        XCTAssertEqual(record.verification, .clean)
    }

    @MainActor func testUnencryptedIsNotSuccessfulDecryptionOrExport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("plain.ipa")
        try Data([1, 2, 3]).write(to: source)
        let records = DecryptRecordStore(directory: root)
        let service = FairPlayService(records: records) { _, _, _, _ in throw FairPlayDecryptor.Failure.alreadyPlain }
        service.start(source: source, displayName: "Plain")
        await finish(service)
        XCTAssertEqual(records.records.first?.state, .plain)
        XCTAssertEqual(records.records.first?.counts.decrypted, 0)
        XCTAssertEqual(records.records.first?.verification, DecryptVerificationResult.none)
        XCTAssertNil(service.resultURL)
        XCTAssertFalse(service.canExport)
        XCTAssertEqual(try Data(contentsOf: source), Data([1, 2, 3]))
    }

    @MainActor func testFailureDoesNotPublishOrModifySource() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("failed.ipa")
        try Data([4, 5]).write(to: source)
        let records = DecryptRecordStore(directory: root)
        let service = FairPlayService(records: records) { _, _, _, _ in throw FairPlayDecryptor.Failure.packFailed("fixture write failure") }
        service.start(source: source, displayName: "Failure")
        await finish(service)
        XCTAssertEqual(service.phase, .failed)
        XCTAssertEqual(records.records.first?.state, .failed)
        XCTAssertNotNil(records.records.first?.failure)
        XCTAssertNil(service.resultURL)
        XCTAssertEqual(try Data(contentsOf: source), Data([4, 5]))
    }

    @MainActor func testCancelRetainsOwnershipAndRejectsConcurrentStart() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.ipa")
        let second = root.appendingPathComponent("second.ipa")
        let records = DecryptRecordStore(directory: root)
        let entered = expectation(description: "worker entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let service = FairPlayService(records: records) { _, cancelled, _, _ in
            entered.fulfill()
            guard release.wait(timeout: .now() + 3) == .success else { throw FairPlayDecryptor.Failure.badArchive("test watchdog") }
            XCTAssertTrue(cancelled())
            throw FairPlayDecryptor.Failure.cancelled
        }
        service.start(source: first, displayName: "First")
        await fulfillment(of: [entered], timeout: 2)
        let id = service.activeRecordID
        service.start(source: second, displayName: "Second")
        service.reset()
        XCTAssertTrue(service.isRunning, "Reset must not release a blocking worker early")
        XCTAssertEqual(service.activeRecordID, id)
        XCTAssertEqual(service.activeSourceURL, first.standardizedFileURL)
        XCTAssertEqual(records.records.count, 1)
        release.signal()
        await finish(service)
        XCTAssertEqual(service.phase, .cancelled)
        XCTAssertEqual(records.records.first?.state, .cancelled)
        XCTAssertNil(service.resultURL)
    }

    private func archive(in root: URL, payload: Data = Data("fixture bytes".utf8)) throws -> URL {
        let file = root.appendingPathComponent("fixture.ipa")
        do {
            let zip = try Archive(url: file, accessMode: .create)
            try zip.addEntry(with: "Payload/Fixture.app/Binary", type: .file, uncompressedSize: Int64(payload.count), compressionMethod: .none) { position, size in
                payload.subdata(in: Int(position)..<min(Int(position) + size, payload.count))
            }
        }
        return file
    }

    func testActualZIPBudgetRejectsBeforeWritingOversizedChunk() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try archive(in: root)
        let original = try Data(contentsOf: file)
        let destination = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let zip = try Archive(url: file, accessMode: .read)
        XCTAssertThrowsError(try FairPlayDecryptor.unpack(zip, to: destination, limit: 2, isCancelled: { false }))
        XCTAssertEqual(try Data(contentsOf: file), original)
        let bytes = try Data(contentsOf: destination.appendingPathComponent("Payload/Fixture.app/Binary"))
        XCTAssertLessThanOrEqual(bytes.count, 2)
    }

    func testActualZIPCancellationDoesNotExtract() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try archive(in: root)
        let destination = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FairPlayDecryptor.unpack(Archive(url: file, accessMode: .read), to: destination, limit: 100, isCancelled: { true })) { error in
            guard let failure = error as? FairPlayDecryptor.Failure, case .cancelled = failure else { return XCTFail("Expected cancellation") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testActualZIPCRCAndOutputBytes() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("fixture bytes".utf8)
        let file = try archive(in: root, payload: payload)
        let destination = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FairPlayDecryptor.unpack(Archive(url: file, accessMode: .read), to: destination, limit: 100, isCancelled: { false })
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Payload/Fixture.app/Binary")), payload)
        var damaged = try Data(contentsOf: file)
        let range = try XCTUnwrap(damaged.range(of: payload))
        damaged[range.lowerBound] ^= 1
        let corrupt = root.appendingPathComponent("corrupt.ipa")
        try damaged.write(to: corrupt)
        let badDestination = root.appendingPathComponent("bad-work")
        try FileManager.default.createDirectory(at: badDestination, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FairPlayDecryptor.unpack(Archive(url: corrupt, accessMode: .read), to: badDestination, limit: 100, isCancelled: { false }))
    }

    func testDuplicateDecryptGateRequiresSameSourceAndVerifiedSuccessfulOutput() {
        var record = DecryptRecord(sourceName: "app.ipa", sourceBytes: 10, appName: "App")
        record.sourcePath = "Downloads/app.ipa"
        record.sourceIdentity = "app.ipa#10#1#file-A"
        record.state = .finished
        record.verification = .clean
        record.counts.decrypted = 1

        XCTAssertTrue(DecryptDuplicatePolicy.matches(record, sourcePath: "Downloads/app.ipa", sourceIdentity: "app.ipa#10#1#file-A", hasVerifiedOutput: true))
        XCTAssertFalse(DecryptDuplicatePolicy.matches(record, sourcePath: "Downloads/app.ipa", sourceIdentity: "app.ipa#10#2#file-A", hasVerifiedOutput: true))
        XCTAssertFalse(DecryptDuplicatePolicy.matches(record, sourcePath: "Downloads/app.ipa", sourceIdentity: "app.ipa#10#1#file-A", hasVerifiedOutput: false))
        XCTAssertFalse(DecryptDuplicatePolicy.matches(record, sourcePath: "other/app.ipa", sourceIdentity: "app.ipa#10#1#file-A", hasVerifiedOutput: true))
        record.verification = .partial
        XCTAssertFalse(DecryptDuplicatePolicy.matches(record, sourcePath: "Downloads/app.ipa", sourceIdentity: "app.ipa#10#1#file-A", hasVerifiedOutput: true))
    }
}
