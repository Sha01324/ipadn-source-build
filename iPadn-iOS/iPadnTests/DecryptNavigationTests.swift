import XCTest
import SwiftUI
import UIKit
@testable import iPadn

final class DecryptNavigationTests: XCTestCase {
    private struct Probe: View {
        @Environment(\.packageNavigation) var navigation
        let ready: (PackageNavigation) -> Void
        var body: some View {
            Text("导航测试根页面").navigationTitle("导航测试根页面")
                .onAppear { ready(navigation) }
        }
    }

    /// Real SwiftUI NavigationStack + UIKit host. No decrypt, login or install.
    @MainActor
    func testResultThenTechnicalDetailsAndOneBackPerLevel() async throws {
        AppText.locale = Locale(identifier: "zh-Hans")
        let store = ToolStore(navigationTestSettings: ToolSettings())
        let sharedCount = FairPlayPresentation.shared.path.count
        var navigation: PackageNavigation?
        let content = PackageNavigationStack { Probe { navigation = $0 } }
            .environmentObject(store).environmentObject(store.downloads)
        let host = UIHostingController(rootView: content)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        for _ in 0..<60 {
            if navigation != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let local = try XCTUnwrap(navigation)
        XCTAssertTrue(local.isLocal)
        let recordID = UUID()
        local.push(.record(recordID))
        try await waitForTitle("解密详情", in: host)
        local.push(.log(recordID))
        try await waitForTitle("技术日志与详情", in: host)
        XCTAssertEqual(FairPlayPresentation.shared.path.count, sharedCount, "A sheet must not mutate the workbench stack")
        let nav = try XCTUnwrap(navigationController(in: host))
        XCTAssertEqual(nav.viewControllers.count, 3)
        nav.popViewController(animated: false)
        try await waitForTitle("解密详情", in: host)
        XCTAssertEqual(nav.viewControllers.count, 2)
        nav.popViewController(animated: false)
        try await waitForTitle("导航测试根页面", in: host)
        XCTAssertEqual(nav.viewControllers.count, 1)
    }

    @MainActor
    private func navigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        return controller.children.lazy.compactMap { navigationController(in: $0) }.first
    }

    @MainActor
    private func waitForTitle(_ title: String, in host: UIViewController) async throws {
        for _ in 0..<80 {
            if navigationController(in: host)?.topViewController?.navigationItem.title == title { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(navigationController(in: host)?.topViewController?.navigationItem.title, title)
    }
}

#if DEBUG
extension DecryptNavigationTests {
    /// Uses the production task Form and NavigationLinks, never local.push to skip the entry.
    @MainActor
    func testRealTaskEntryRecentResultLogAndRepeatedBackInBothModes() async throws {
        for proMode in [false, true] {
            try await withFixture(proMode: proMode) { store, presentation, job, file in
                let root = PackageNavigationStack(presentation: presentation) {
                    DownloadTaskDetailContent(job: job, displayApp: job.app, file: file, packages: presentation, done: {})
                }.environmentObject(store).environmentObject(store.downloads)
                try await withHost(root) { host in
                    try await waitForTitle("任务详情", in: host)
                    let nav = try XCTUnwrap(navigationController(in: host))
                    for _ in 0..<3 {
                        try await tapLink("download.details.decrypt", in: host)
                        try await waitForTitle("砸壳 / 解密", in: host)
                        XCTAssertEqual(nav.viewControllers.count, 2)
                        try await tapLink("downloaded-ipa.result", in: host)
                        try await waitForTitle("解密详情", in: host)
                        XCTAssertEqual(nav.viewControllers.count, 3, "One visible result, no hidden entry pushes")
                        try await tapLink("decrypt-result.log", in: host)
                        try await waitForTitle("技术日志与详情", in: host)
                        XCTAssertEqual(nav.viewControllers.count, 4)
                        for (title, count) in [("解密详情", 3), ("砸壳 / 解密", 2), ("任务详情", 1)] {
                            nav.popViewController(animated: false)
                            try await waitForTitle(title, in: host)
                            XCTAssertEqual(nav.viewControllers.count, count, "Exactly one back per level")
                        }
                    }
                }
            }
        }
    }

    /// The independent downloaded-IPA sheet starts at the entry, not at task details.
    @MainActor
    func testStandaloneDownloadedEntryWithNilJobKeepsLocalResultAndLog() async throws {
        try await withFixture(proMode: false, linkedJob: false) { store, presentation, _, file in
            let root = PackageNavigationStack(presentation: presentation) {
                DownloadedIPADecryptView(file: file, job: nil, displayName: "Navigation fixture", presentation: presentation)
            }.environmentObject(store).environmentObject(store.downloads)
            try await withHost(root) { host in
                try await waitForTitle("砸壳 / 解密", in: host)
                let nav = try XCTUnwrap(navigationController(in: host))
                for _ in 0..<3 {
                    try await tapLink("downloaded-ipa.result", in: host)
                    try await waitForTitle("解密详情", in: host)
                    try await tapLink("decrypt-result.log", in: host)
                    try await waitForTitle("技术日志与详情", in: host)
                    XCTAssertEqual(nav.viewControllers.count, 3)
                    nav.popViewController(animated: false)
                    try await waitForTitle("解密详情", in: host)
                    nav.popViewController(animated: false)
                    try await waitForTitle("砸壳 / 解密", in: host)
                    XCTAssertEqual(nav.viewControllers.count, 1)
                }
            }
        }
    }

    @MainActor
    private func withFixture(proMode: Bool, linkedJob: Bool = true,
        run: (ToolStore, FairPlayPresentation, DownloadJob, URL) async throws -> Void) async throws {
        let oldLocale = AppText.locale
        AppText.locale = Locale(identifier: "zh-Hans")
        defer { AppText.locale = oldLocale }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("navigation.ipa")
        // Deliberately invalid archive: detection cannot launch decryption or read an account.
        try Data("navigation fixture".utf8).write(to: file)
        let job = DownloadJob(app: StoreApp(id: "navigation-fixture", name: "Navigation fixture"), status: .completed)
        let record = DecryptRecord(sourceJobID: linkedJob ? job.id : nil, sourceName: file.lastPathComponent,
                                   sourceBytes: 18, appName: job.app.name, state: .plain)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([record]).write(to: directory.appendingPathComponent("fairplay-records.json"))
        let records = DecryptRecordStore(directory: directory)
        records.load()
        let presentation = FairPlayPresentation(records: records)
        var settings = ToolSettings(); settings.proMode = proMode
        let store = ToolStore(navigationTestSettings: settings)
        let shared = FairPlayPresentation.shared
        let count = shared.path.count
        let routes = shared.routes
        let revision = shared.navigationRevision
        defer {
            XCTAssertEqual(shared.path.count, count, "Local sheets cannot alter shared workbench depth")
            XCTAssertEqual(shared.routes, routes, "Local sheets cannot alter workbench routes")
            XCTAssertEqual(shared.navigationRevision, revision, "Local sheets cannot reset the workbench")
        }
        try await run(store, presentation, job, file)
    }

    @MainActor
    private func withHost<Content: View>(_ root: Content,
        run: (UIHostingController<Content>) async throws -> Void) async throws {
        let host = UIHostingController(rootView: root)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previousKey = scene?.windows.first(where: { $0.isKeyWindow })
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() }
        host.view.layoutIfNeeded()
        try await run(host)
    }

    /// Drive the real SwiftUI List row through its UIKit selection delegate.
    /// Scrolls all rows because the result/log links can initially be offscreen.
    @MainActor
    private func tapLink(_ identifier: String, in host: UIViewController) async throws {
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func containsID(_ object: NSObject, depth: Int = 0) -> Bool {
            guard depth < 20 else { return false }
            if (object as? UIAccessibilityIdentification)?.accessibilityIdentifier == identifier { return true }
            if let view = object as? UIView, view.subviews.contains(where: { containsID($0, depth: depth + 1) }) { return true }
            return (object.accessibilityElements ?? []).contains { element in
                guard let element = element as? NSObject else { return false }
                return containsID(element, depth: depth + 1)
            }
        }
        let top = try XCTUnwrap(navigationController(in: host)?.topViewController)
        for _ in 0..<20 {
            top.view.layoutIfNeeded()
            for list in views(top.view).compactMap({ $0 as? UICollectionView }) {
                for section in 0..<list.numberOfSections {
                    for row in 0..<list.numberOfItems(inSection: section) {
                        let index = IndexPath(item: row, section: section)
                        list.scrollToItem(at: index, at: .centeredVertically, animated: false)
                        list.layoutIfNeeded()
                        guard let cell = list.cellForItem(at: index), containsID(cell) else { continue }
                        let delegate = try XCTUnwrap(list.delegate)
                        XCTAssertTrue(delegate.responds(to: #selector(UICollectionViewDelegate.collectionView(_:didSelectItemAt:))))
                        delegate.collectionView?(list, didSelectItemAt: index)
                        return
                    }
                }
            }
            for list in views(top.view).compactMap({ $0 as? UITableView }) {
                for section in 0..<list.numberOfSections {
                    for row in 0..<list.numberOfRows(inSection: section) {
                        let index = IndexPath(row: row, section: section)
                        list.scrollToRow(at: index, at: .middle, animated: false)
                        list.layoutIfNeeded()
                        guard let cell = list.cellForRow(at: index), containsID(cell) else { continue }
                        let delegate = try XCTUnwrap(list.delegate)
                        delegate.tableView?(list, didSelectRowAt: index)
                        return
                    }
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Production NavigationLink not found: \(identifier)")
        throw NSError(domain: "DecryptNavigationTests", code: 1)
    }
}
#endif
