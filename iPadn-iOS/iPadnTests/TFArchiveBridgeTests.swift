import Foundation
import XCTest
import TestFlightKit

/// No account, network, Keychain or shared session state. Real linked bridge/CRC path.
final class TFArchiveBridgeTests: XCTestCase {
    private let fixture = "UEsDBBQAAAAAAEgIh11JYMDyOgEAADoBAAAeAAAAUGF5bG9hZC9GaXh0dXJlLmFwcC9JbmZvLnBsaXN0PD94bWwgdmVyc2lvbj0iMS4wIiBlbmNvZGluZz0iVVRGLTgiPz4KPCFET0NUWVBFIHBsaXN0IFBVQkxJQyAiLS8vQXBwbGUvL0RURCBQTElTVCAxLjAvL0VOIiAiaHR0cDovL3d3dy5hcHBsZS5jb20vRFREcy9Qcm9wZXJ0eUxpc3QtMS4wLmR0ZCI+CjxwbGlzdCB2ZXJzaW9uPSIxLjAiPgo8ZGljdD4KCTxrZXk+Q0ZCdW5kbGVFeGVjdXRhYmxlPC9rZXk+Cgk8c3RyaW5nPkZpeHR1cmU8L3N0cmluZz4KCTxrZXk+Q0ZCdW5kbGVJZGVudGlmaWVyPC9rZXk+Cgk8c3RyaW5nPnRlc3Qub2ZmbGluZS5icmlkZ2U8L3N0cmluZz4KPC9kaWN0Pgo8L3BsaXN0PgpQSwMEFAAAAAAASAiHXQAAAAAAAAAAAAAAABkAAABQYXlsb2FkL0ZpeHR1cmUuYXBwL2VtcHR5UEsDBBQAAAAAAEgIh10AAAAAAAAAAAAAAAAbAAAAUGF5bG9hZC9GaXh0dXJlLmFwcC9mb2xkZXIvUEsBAhQDFAAAAAAASAiHXUlgwPI6AQAAOgEAAB4AAAAAAAAAAAAAAIABAAAAAFBheWxvYWQvRml4dHVyZS5hcHAvSW5mby5wbGlzdFBLAQIUAxQAAAAAAEgIh10AAAAAAAAAAAAAAAAZAAAAAAAAAAAAAACAAXYBAABQYXlsb2FkL0ZpeHR1cmUuYXBwL2VtcHR5UEsBAhQDFAAAAAAASAiHXQAAAAAAAAAAAAAAABsAAAAAAAAAAAAQAP1BrQEAAFBheWxvYWQvRml4dHVyZS5hcHAvZm9sZGVyL1BLBQYAAAAAAwADANwAAADmAQAAAAA="
    private func withArchive(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.ipa")
        try XCTUnwrap(Data(base64Encoded: fixture)).write(to: file)
        try body(file)
    }
    private func metadata(_ blobs: [Data]) throws -> Data {
        let xml = try PropertyListSerialization.data(fromPropertyList: ["sinfs": blobs.map { ["sinf": $0] }], format: .xml, options: 0)
        return try JSONSerialization.data(withJSONObject: ["data": ["sinf": String(decoding: xml, as: UTF8.self)]])
    }
    func testRealBridgeReadsEmptyMembersAndVerifiesCRC() throws {
        try withArchive { file in
            XCTAssertEqual(TFSINF.memberCount(ipa: file), 3)
            XCTAssertEqual(TFSINF.members(ipa: file).count, 3)
            XCTAssertEqual(TFSINF.bundleID(ipa: file), "test.offline.bridge")
            XCTAssertEqual(try TFSINF.verifyArchive(ipa: file), 3)
        }
    }
    func testRealBridgeInstallsAndReplacesWithoutDuplicateMember() throws {
        try withArchive { file in
            let first = try TFSINF.install(metadata: metadata([Data("one".utf8)]), ipa: file)
            XCTAssertEqual(first.addedCount, 1)
            XCTAssertEqual(first.members, 4)
            XCTAssertEqual(first.paths, ["Payload/Fixture.app/SC_Info/Fixture.sinf"])
            let second = try TFSINF.install(metadata: metadata([Data("replacement".utf8)]), ipa: file)
            XCTAssertEqual(second.addedCount, 0)
            XCTAssertEqual(second.members, 4)
            XCTAssertEqual(second.sizes, [11])
            XCTAssertEqual(try TFSINF.verifyArchive(ipa: file), 4)
        }
    }
    func testRealBridgeRejectsCorruptMemberCRC() throws {
        try withArchive { file in
            var bytes = try Data(contentsOf: file)
            // Corrupt stored Info.plist content, leaving both ZIP CRC fields unchanged.
            let marker = try XCTUnwrap(bytes.range(of: Data("test.offline.bridge".utf8)))
            bytes[marker.lowerBound] ^= 1
            try bytes.write(to: file)
            XCTAssertThrowsError(try TFSINF.verifyArchive(ipa: file))
        }
    }
    func testRealBridgeRejectsMissingAndTruncatedArchives() throws {
        try withArchive { file in
            let original = try Data(contentsOf: file)
            try original.dropLast(30).write(to: file)
            XCTAssertThrowsError(try TFSINF.verifyArchive(ipa: file))
            XCTAssertEqual(TFSINF.memberCount(ipa: file.appendingPathExtension("missing")), -1)
        }
    }
    func testSINFCountMismatchDoesNotModifyIPA() throws {
        try withArchive { file in
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try TFSINF.install(metadata: metadata([Data([1]), Data([2])]), ipa: file))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }
}
