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
        let store = ToolStore(downloadManager: DownloadManager(previewJobs: []))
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
