"""Exercise the actual metadata store on Linux with publisher-only shims.

Combine observation is irrelevant to these file-lifecycle checks. The store's
Foundation implementation is compiled unchanged except for its Combine import.
"""
import os
import subprocess
from pathlib import Path

root=Path(__file__).resolve().parents[1]
folder=Path(os.environ.get('IPADN_RECORD_CHECK_OUT', str(root/'artifacts/uiux/store-checks')))
folder.mkdir(parents=True,exist_ok=True)
# Compile the exact production path validator without pulling unrelated ZIP/UI dependencies
# into this Foundation-only store check. Fail closed if its source boundary changes.
package=(root/'iPadn-iOS/iPadn/Services/PackageService.swift').read_text(encoding='utf-8')
start=package.index('    static func isSafeArchivePath(_ path: String) -> Bool {')
end=package.index('\n    static func safeName(', start)
validator=package[start:end]
assert validator.count('{') == validator.count('}'), 'Path validator extraction boundary changed'
(folder/'PackagePath.swift').write_text('import Foundation\nenum PackageService {\n'+validator+'\n}\n',encoding='utf-8')
source=(root/'iPadn-iOS/iPadn/Services/FairPlay/DecryptRecordStore.swift').read_text(encoding='utf-8')
(folder/'Store.swift').write_text(source.replace('import Combine',''),encoding='utf-8')
(folder/'Shims.swift').write_text('''import Foundation
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
enum AppText {
    static func text(_ value: String) -> String { value }
}
enum FairPlayEnvironment {
    static let documentsDirectory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipadn-record-test-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}
''',encoding='utf-8')
(folder/'Main.swift').write_text('''import Foundation
func waitUntil(timeout: TimeInterval = 3.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}
@main struct Check {
    @MainActor static func main() throws {
        let directory = FairPlayEnvironment.documentsDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("original.ipa")
        try Data("original-fixture".utf8).write(to: source)
        let store = DecryptRecordStore()
        store.load()
        let nested = directory.appendingPathComponent("TestFlight/fixture/source.ipa")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("nested-source".utf8).write(to: nested)
        var precise = DecryptRecord(sourcePath: "TestFlight/fixture/source.ipa", sourceName: "source.ipa", sourceBytes: 13, appName: "Fixture")
        precondition(store.sourceURL(for: precise) == nested.resolvingSymlinksInPath())
        for unsafe in ["../original.ipa", "/original.ipa", "TestFlight//source.ipa", "TestFlight/./source.ipa", "TestFlight/../original.ipa", "TestFlight\\\\source.ipa"] {
            precise.sourcePath = unsafe
            precondition(store.sourceURL(for: precise) == nil, "Unsafe exact source must not resolve: " + unsafe)
        }
        precise.sourcePath = "TestFlight/missing.ipa"
        precondition(store.sourceURL(for: precise) == nil)
        let outside = directory.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString + ".ipa")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("escape.ipa"), withDestinationURL: outside)
        precise.sourcePath = "escape.ipa"
        precondition(store.sourceURL(for: precise) == nil, "Symlink outside store root must not resolve")
        print("PASS: 9 exact-source lookup and traversal/symlink boundary checks")
        let record = DecryptRecord(sourceName: "original.ipa", sourceBytes: 16, appName: "Fixture", state: .running)
        store.upsert(record)
        let file = directory.appendingPathComponent("fairplay-records.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        precondition(waitUntil { FileManager.default.fileExists(atPath: file.path) }, "First save must create the history file")
        let persisted = try decoder.decode([DecryptRecord].self, from: Data(contentsOf: file))
        precondition(persisted.count == 1 && persisted[0].state == .running)
        let restored = DecryptRecordStore(); restored.load()
        precondition(restored.records.first?.state == .interrupted, "A dead process cannot have a live task")
        precondition(restored.records.first?.failure?.kind == .interrupted)
        restored.remove(id: record.id)
        precondition(waitUntil {
            guard let data = try? Data(contentsOf: file),
                  let items = try? decoder.decode([DecryptRecord].self, from: data) else { return false }
            return items.isEmpty
        }, "Removing metadata must persist")
        let original = try Data(contentsOf: source)
        precondition(original == Data("original-fixture".utf8), "Removing metadata must preserve IPA files")
        for n in 0..<55 { restored.upsert(DecryptRecord(sourceName: "\\(n).ipa", sourceBytes: n, appName: "Fixture", state: .finished)) }
        precondition(restored.records.count == 50)
        precondition(waitUntil {
            guard let data = try? Data(contentsOf: file),
                  let items = try? decoder.decode([DecryptRecord].self, from: data) else { return false }
            return items.count == 50
        }, "Retention limit must persist")
        restored.load()
        precondition(restored.records.count == 50, "Loading must be idempotent")
        print("PASS: 7 first-save, interruption recovery, retention and file-preservation checks")
    }
}
''',encoding='utf-8')
def wsl(path):
    path = Path(path).resolve()
    if path.drive:
        return '/mnt/'+path.drive[0].lower()+path.as_posix().split(':',1)[1]
    return path.as_posix()
files=[root/'iPadn-iOS/iPadn/Services/FairPlay/DecryptRecord.swift',folder/'Shims.swift',folder/'PackagePath.swift',folder/'Store.swift',folder/'Main.swift']
command='swiftc '+' '.join("'"+wsl(p)+"'" for p in files)+' -o /tmp/ipadn-record-check && /tmp/ipadn-record-check'
runner = ['wsl','-d','Ubuntu','--','bash','-lc',command] if os.name == 'nt' else ['bash','-lc',command]
subprocess.run(runner,check=True)
