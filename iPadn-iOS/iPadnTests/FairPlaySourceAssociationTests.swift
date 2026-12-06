import Foundation
import XCTest
@testable import iPadn

final class FairPlaySourceAssociationTests: XCTestCase {
    @MainActor func testPreciseSourceCannotBeReplacedBySameNameAndSizeJob() throws {
        LocalResources.ensureDirectoriesExist()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "SourceAssociation-\(UUID().uuidString).ipa"
        let source = root.appendingPathComponent("TestFlight/" + name)
        let other = LocalResources.packages.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other) }
        try Data([1, 2, 3]).write(to: source)
        try Data([4, 5, 6]).write(to: other)
        let job = DownloadJob(app: StoreApp(id: "fixture", name: "Synthetic"), status: .completed, localFilename: name)
        let manager = DownloadManager(previewJobs: [job])
        let ui = FairPlayPresentation(records: DecryptRecordStore(directory: root))
        var record = DecryptRecord(sourceJobID: nil, sourcePath: "TestFlight/" + name, sourceName: name, sourceBytes: 3, appName: "Fixture")
        XCTAssertEqual(ui.source(for: record, manager: manager), source.resolvingSymlinksInPath())
        XCTAssertNil(ui.job(for: record, manager: manager))
        // Even a stale/reused job ID must not override the precise source path.
        record.sourceJobID = job.id
        XCTAssertEqual(ui.source(for: record, manager: manager), source.resolvingSymlinksInPath())
        XCTAssertNil(ui.job(for: record, manager: manager))
        try FileManager.default.removeItem(at: source)
        XCTAssertNil(ui.source(for: record, manager: manager))
        XCTAssertNil(ui.job(for: record, manager: manager))
        // Only checkpoint-era records without a precise key retain the old fallback.
        record.sourcePath = nil
        record.sourceJobID = nil
        XCTAssertEqual(ui.job(for: record, manager: manager)?.id, job.id)
        XCTAssertEqual(ui.source(for: record, manager: manager), other)
    }

    @MainActor func testPreciseSourceStillFindsMatchingDownloadJob() throws {
        LocalResources.ensureDirectoriesExist()
        let name = "SourceAssociation-\(UUID().uuidString).ipa"
        let source = LocalResources.packages.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: source) }
        try Data([1, 2, 3]).write(to: source)
        let job = DownloadJob(app: StoreApp(id: "fixture", name: "Synthetic"), status: .completed, localFilename: name)
        let manager = DownloadManager(previewJobs: [job])
        let ui = FairPlayPresentation()
        let record = DecryptRecord(sourceJobID: nil, sourcePath: FairPlayEnvironment.sourceKey(source), sourceName: name, sourceBytes: 3, appName: "Fixture")
        XCTAssertEqual(ui.job(for: record, manager: manager)?.id, job.id)
        XCTAssertEqual(ui.source(for: record, manager: manager), source.resolvingSymlinksInPath())
    }
}
