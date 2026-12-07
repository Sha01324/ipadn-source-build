import Foundation

/// Labels and export identity only; verification and file provenance remain in the store.
enum DecryptExportPolicy {
    static func url(isPlain: Bool, source: URL?, output: URL?) -> URL? {
        if isPlain { return source }
        guard let output else { return nil }
        // Never present the original archive as a successful decrypted product.
        if let source, output.standardizedFileURL.resolvingSymlinksInPath() == source.standardizedFileURL.resolvingSymlinksInPath() { return nil }
        return output
    }

    static func filename(appName: String, version: String?, isPlain: Bool, verified: Bool) -> String {
        let parts = [appName, version ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let base = parts.isEmpty ? "IPA" : parts.joined(separator: "_")
        return base + (isPlain ? "_original" : verified ? "_decrypted" : "_PARTIAL") + ".ipa"
    }

    static func saveTitle(isPlain: Bool) -> String { isPlain ? "保存原始 IPA" : "保存解密后 IPA" }
    static func shareTitle(isPlain: Bool) -> String { isPlain ? "分享原始 IPA" : "分享解密后 IPA" }
}
