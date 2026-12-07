import XCTest
@testable import iPadn

final class DecryptExportPolicyTests: XCTestCase {
    func testSuccessfulExportNeverFallsBackToOriginal() {
        let source = URL(fileURLWithPath: "/original.ipa")
        let output = URL(fileURLWithPath: "/Decrypted/result.ipa")
        XCTAssertEqual(DecryptExportPolicy.url(isPlain: false, source: source, output: output), output)
        XCTAssertNil(DecryptExportPolicy.url(isPlain: false, source: source, output: nil))
        XCTAssertNil(DecryptExportPolicy.url(isPlain: false, source: source, output: source))
        XCTAssertEqual(DecryptExportPolicy.url(isPlain: true, source: source, output: output), source)
        XCTAssertNil(DecryptExportPolicy.url(isPlain: true, source: nil, output: output))
    }

    func testNamesAndButtonsDistinguishPlainVerifiedAndPartial() {
        XCTAssertEqual(DecryptExportPolicy.filename(appName: "示例应用", version: " 2.3.8 ", isPlain: false, verified: true), "示例应用_2.3.8_decrypted.ipa")
        XCTAssertEqual(DecryptExportPolicy.filename(appName: "示例应用", version: nil, isPlain: true, verified: true), "示例应用_original.ipa")
        XCTAssertEqual(DecryptExportPolicy.filename(appName: "示例应用", version: "1", isPlain: false, verified: false), "示例应用_1_PARTIAL.ipa")
        XCTAssertEqual(DecryptExportPolicy.filename(appName: " ", version: nil, isPlain: false, verified: true), "IPA_decrypted.ipa")
        XCTAssertEqual(DecryptExportPolicy.saveTitle(isPlain: false), "保存解密后 IPA")
        XCTAssertEqual(DecryptExportPolicy.shareTitle(isPlain: false), "分享解密后 IPA")
        XCTAssertEqual(DecryptExportPolicy.saveTitle(isPlain: true), "保存原始 IPA")
        XCTAssertEqual(DecryptExportPolicy.shareTitle(isPlain: true), "分享原始 IPA")
    }

    func testSourceSymlinkCannotMasqueradeAsOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.ipa")
        let alias = root.appendingPathComponent("decrypted.ipa")
        try Data("original".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        XCTAssertNil(DecryptExportPolicy.url(isPlain: false, source: source, output: alias))
        XCTAssertEqual(try Data(contentsOf: source), Data("original".utf8))
    }
}
