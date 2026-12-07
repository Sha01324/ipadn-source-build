"""Offline source wiring checks; not a substitute for the accompanying XCTest/UI tests.
Run: python3 iPadnTests/test_navigation_routes.py [source-root]
No Apple services, build generation, or network access.
"""
import pathlib
import sys
import unittest

NATIVE_AUTHENTICATION = '--native-authentication' in sys.argv
if NATIVE_AUTHENTICATION:
    sys.argv.remove('--native-authentication')
ROOT = pathlib.Path(sys.argv.pop(1)) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[1]


def read(path):
    return (ROOT / path).read_text()


def between(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class NavigationRouteSourceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.store = read('iPadn/App/ToolStore.swift')
        cls.root = read('iPadn/Views/SharedViews.swift')
        cls.search = read('iPadn/Views/SearchView.swift')
        cls.intents = read('iPadn/App/ToolIntents.swift')

    def test_external_route_resets_before_selection_and_search(self):
        route = between(self.store, 'func openExternalSearch(', 'func openAccountList(')
        self.assertLess(route.index('searchNavigationRevision = UUID()'), route.index('selectTab(.search)'))
        self.assertLess(route.index('selectTab(.search)'), route.index('search(text)'))
        self.assertNotIn('accountNav.', route)
        self.assertEqual(self.store.count('searchNavigationRevision = UUID()'), 2, 'Only declaration and explicit external route may change identity')

    def test_both_url_forms_and_intent_perform_share_route(self):
        urls = between(self.store, 'func handleURL(', 'func exportBackup(')
        self.assertIn('openExternalSearch(id)', urls)
        self.assertIn('openExternalSearch(url.absoluteString)', urls)
        self.assertNotIn('selectTab(.search); search(', urls)
        intent = between(self.intents, 'struct SearchAppIntent:', 'struct ImportIPAIntent:')
        self.assertIn('AppContainer.shared.openExternalSearch(query)', intent)
        self.assertLess(intent.index('SearchQuery.parse(query)'), intent.index('openExternalSearch(query)'))
        self.assertNotIn('selectTab(', intent)

    def test_search_stack_identity_is_bound_in_actual_root(self):
        stacks = between(self.root, '@ViewBuilder private func pageStack(', '@ViewBuilder private func tabLabel(')
        search_stack = between(stacks, 'case .search:', 'default:')
        self.assertIn('NavigationStack { page(id) }', search_stack)
        self.assertIn('.id(store.searchNavigationRevision)', search_stack)
        self.assertEqual(self.root.count('searchNavigationRevision'), 1)
        self.assertIn('AccountsTabStack(nav: store.accountNav)', stacks)
        self.assertIn('NavigationStack(path: $packages.path)', stacks)

    def test_ordinary_selection_has_no_reset_side_effects(self):
        select = between(self.store, 'func selectTab(', '// Only explicit external searches')
        self.assertIn('tabs.select(id, in: tabOrder)', select)
        for forbidden in ['reset(', 'setRoutes(', 'searchNavigationRevision', 'search(']:
            self.assertNotIn(forbidden, select)
        binding = between(self.root, 'private var tabSelectionBinding:', 'var body: some View {')
        self.assertEqual(binding.count('store.selectTab('), 2, 'TabView and split sidebar must still use ordinary selection')
        search = between(self.store, 'func search(', 'private func knownApp(')
        self.assertNotIn('searchNavigationRevision', search)

    def test_error_action_uses_list_route_not_account_selection(self):
        action = between(self.store, 'errorAction = ErrorAction(title: AppText.text("切换账号"))', 'func startDownload(')
        self.assertIn('self.openAccountList()', action)
        self.assertNotIn('self.selectTab(', action)
        route = between(self.store, 'func openAccountList(', 'func openAccountReauthentication(')
        self.assertLess(route.index('accountNav.reset()'), route.index('selectTab(.accounts)'))
        self.assertNotIn('apple.select(', route)

    def test_named_reauth_menu_preserves_identity_and_active_account(self):
        route = between(self.store, 'func openAccountReauthentication(', 'var tab: Int')
        self.assertIn('accountNav.setRoutes([.reauthenticate(accountID)])', route)
        self.assertIn('selectTab(.accounts)', route)
        self.assertNotIn('apple.select(', route)
        menu = between(self.search, 'struct AccountMenuButton:', 'struct AccountAvatar:')
        expired = between(menu, 'if account.needsReauthentication {', '} else {')
        self.assertIn('store.openAccountReauthentication(account.id)', expired)
        self.assertNotIn('apple.select(', expired)
        self.assertIn('apple.select(account.id)', menu, 'Valid-account selection must remain unchanged')
        destination = between(self.root, 'case .reauthenticate(let id):', 'case .installedApps:')
        self.assertIn('LoginView(initialAccountID: id)', destination)

    def test_native_tests_call_production_entries_and_ui_asserts_visibility(self):
        core = read('iPadnTests/CoreTests.swift')
        ui = read('iPadnUITests/InteractionTests.swift')
        for entry in ['testExternalSearchURLsResetOnlySearchStackAndPublishFixtureB',
                      'testSearchAppIntentPerformUsesExternalSearchRoute',
                      'testStorefrontSwitchAccountActionOpensListWithoutChangingActiveAccount',
                      'testNamedReauthenticationReplacesOldAccountPathButOrdinaryTabsPreserveIt']:
            self.assertIn('func ' + entry, core)
        self.assertIn('_ = try await intent.perform()', core)
        self.assertIn('action?.perform()', core)
        navigation = between(core, 'func testExternalSearchURLsResetOnlySearchStackAndPublishFixtureB()', 'func testExternalDownloadURLSchemeRequiresConfirmationAndBlocksLoopback()')
        self.assertEqual(navigation.count('ToolStore(navigationTestSettings: ToolSettings())'), 4)
        self.assertNotIn('let store = AppContainer.shared', navigation)
        self.assertIn('defer { AppContainer.navigationTestStore = previousStore }', navigation)
        self.assertIn('XCTAssertTrue(AppContainer.shared === store)', navigation)
        isolated = between(self.store, 'init(navigationTestSettings:', '    #endif')
        self.assertIn('settingsWriter = { _ in }', isolated)
        self.assertIn('configuresDownloads = false', isolated)
        self.assertIn('sweepOnInit: false', isolated)
        self.assertNotIn('downloads.configure(', isolated)
        self.assertIn('if configuresDownloads { downloads.configure(settings) }', self.store)
        self.assertIn('AppleService(navigationTestSigner: signer)', isolated)
        self.assertIn('DownloadManager(previewJobs: [])', isolated)
        self.assertIn('prepareVisualPreview()', isolated)
        self.assertIn('lazy var versions = VersionService()', self.store)
        self.assertIn('lazy var metadataStore = VersionMetadataStore()', self.store)
        for forbidden in ['LocalResources.', 'Task {', '.shared', '.sink', 'loadCachedState', '_ = versions', '_ = metadataStore']:
            self.assertNotIn(forbidden, isolated)
        apple = read('iPadn/Services/AppleService.swift')
        isolated_apple = between(apple, 'init(navigationTestSigner:', '    #endif')
        self.assertNotIn('KeychainStore', isolated_apple)
        self.assertNotIn('LocalResources', isolated_apple)
        self.assertIn('LocalResources.defaults.set(encoded, forKey: LocalResources.settings)', self.store,
                      'Normal/UI preview settings must retain their persistent writer')
        for value in ['search.result.1232780281', 'result.isHittable', 'app.copy-id',
                      'second@example.com', 'settings.export-backup']:
            self.assertIn(value, ui)
        app = read('iPadn/App/iPadnApp.swift')
        navigation_preview = between(app, 'if ProcessInfo.processInfo.arguments.contains("--navigation-preview") {', 'if ProcessInfo.processInfo.arguments.contains("--purchased")')
        self.assertIn('store.settings.store = StoreContext()', navigation_preview)
        context = between(read('iPadn/Models/Models.swift'), 'struct StoreContext:', 'struct StoreApp:')
        self.assertIn('var platform: AppPlatform = .iOS', context)
        mac_loader = read('iPadn/Views/AppDetailView.swift').split('private func loadMacInstallers() async {', 1)[1].split('\n}', 1)[0]
        def offline_mac_loader(source):
            guard = 'guard !store.isVisualPreview, store.settings.store.platform == .macOS else { return }'
            return (guard in source and source.index(guard) < source.index('StoreService.search(')
                    and source.index(guard) < source.index('MacInstallerService.find('))
        self.assertTrue(offline_mac_loader(mac_loader))
        self.assertFalse(offline_mac_loader(mac_loader.replace('!store.isVisualPreview, ', '')))
        fixture = between(self.store, 'func search(', 'private func knownApp(')
        self.assertLess(fixture.index('if visualPreview {'), fixture.index('StoreService.search('))


class AuthenticationSourceTests(unittest.TestCase):
    def test_single_sheet_uses_real_dismissal_with_negative_fixture(self):
        root = read('iPadn/Views/SharedViews.swift')
        def valid(source):
            return ('store.authenticationSheetDismissed(id)' in source
                    and 'store.authenticationSucceeded(request.id)' in source
                    and 'store.authenticationSheetPresented(request.id)' in source
                    and '$store.verificationRequest' not in source
                    and '$store.loginPrompt' not in source
                    and 'milliseconds(350)' not in source and 'milliseconds(400)' not in source)
        self.assertTrue(valid(root))
        self.assertFalse(valid(root.replace('store.authenticationSheetDismissed(id)', 'retry()')))
        self.assertFalse(valid(root + 'Task.sleep(for: .milliseconds(400))'))

    def test_retry_is_continuation_not_another_user_tap(self):
        store = read('iPadn/App/ToolStore.swift')
        preparation = between(store, 'private func runDownloadPreparation(', 'func presentStorefrontDownloadError(')
        def valid(source):
            return ('triggerAppStoreAction(' not in source and 'isStillValid()' in source
                    and 'self?.runDownloadPreparation(key: key' in source
                    and 'apple.activeID == accountID' in source
                    and 'operationID: key' in source)
        self.assertTrue(valid(preparation))
        self.assertFalse(valid(preparation.replace('self?.runDownloadPreparation(key: key', 'self?.triggerAppStoreAction(key: key')))
        self.assertFalse(valid(preparation.replace('isStillValid()', 'true')))
        self.assertIn('self.downloads.jobs.contains { $0.id == job.id && $0.status == .failed }', store)
        self.assertIn('treatOutdatedCompletedAsIdle: treatOutdatedCompletedAsIdle) == nil', store)

    def test_all_production_callers_share_coordinator(self):
        store = read('iPadn/App/ToolStore.swift')
        downloads = read('iPadn/Views/DownloadsView.swift')
        detail = read('iPadn/Views/AppDetailView.swift')
        self.assertIn('requestVerification(operationID: "owned-" + id, accountID: id)', store)
        batch = between(store, 'func startDownloads(', 'func removeFollowed(')
        def batch_valid(source):
            return ('requestVerification(operationID: authenticationID, accountID: accountID, retry: retry)' in source
                    and 'requestLogin(accountID: accountID, operationID: authenticationID, retry: retry)' in source
                    and 'continueAfterAuthentication(from: index, kind: .verification)' in source
                    and 'continueAfterAuthentication(from: index, kind: .login)' in source
                    and 'catch AppleAuthError.reauthenticationRequired' in source
                    and 'Array(apps[index...])' in source
                    and 'self.apple.activeID == accountID' in source)
        self.assertTrue(batch_valid(batch))
        self.assertFalse(batch_valid(batch.replace('continueAfterAuthentication(from: index, kind: .login)', 'break')))
        self.assertFalse(batch_valid(batch.replace('Array(apps[index...])', 'apps')))
        self.assertFalse(batch_valid(batch.replace('self.apple.activeID == accountID', 'true')))
        self.assertIn('store.requestVerification(operationID: authenticationID, accountID: accountID)', downloads)
        self.assertIn('store.requestLogin(accountID: accountID, operationID: authenticationID)', downloads)
        self.assertNotIn('ExistingAccountVerificationView(', detail)
        self.assertIn('store.cancelAuthenticationOperation(versionAuthenticationID)', detail)
        self.assertIn('versionAuthenticationID == authenticationID', detail)

    def test_page_owns_requests_and_invalidates_on_exit_with_negative_fixture(self):
        page = read('iPadn/Views/AccountsView.swift').split('struct ExistingAccountVerificationView:', 1)[1]
        def valid(source):
            return (source.count('attempt.start(operation:') == 2
                    and '.onDisappear { attempt.cancel(); busy = false }' in source
                    and 'Button("取消") { attempt.cancel();' in source
                    and source.count('guard apple.activeID == accountID') == 2)
        self.assertTrue(valid(page))
        self.assertFalse(valid(page.replace('attempt.cancel()', 'noop()')))
        self.assertFalse(valid(page.replace('attempt.start(operation:', 'Task(operation:', 1)))


def run_native_authentication_checks():
    """Compiles the exact production helper suffix, not a Python/Swift model.
    The surrounding AppleAuthentication HTTP code requires unavailable iOS types.
    """
    import subprocess
    import tempfile
    source = read('iPadn/Services/AppleAuthentication.swift')
    production = source[source.index('// MARK: - Authentication presentation lifecycle'):]
    with tempfile.TemporaryDirectory(prefix='ipadn-authentication-') as directory:
        directory = pathlib.Path(directory)
        helper = directory / 'AuthenticationLifecycle.swift'
        helper.write_text('import Foundation\n' + production)
        executable = directory / 'authentication-tests'
        subprocess.run(['swiftc', '-parse-as-library', '-swift-version', '5',
                        '-D', 'AUTHENTICATION_NATIVE_TEST', str(helper),
                        str(ROOT / 'iPadnTests/AppleAuthenticationTests.swift'), '-o', str(executable)], check=True)
        subprocess.run([str(executable)], check=True)


def run_native_navigation_isolation_checks():
    """Execute exact production constructors/writer/container getter with platform doubles.
    This checks the isolation seam, not UIKit/Combine/AppIntents runtime behavior.
    """
    import subprocess
    import tempfile
    store = read('iPadn/App/ToolStore.swift')
    apple = read('iPadn/Services/AppleService.swift')
    container = read('iPadn/App/iPadnApp.swift')
    core = read('iPadnTests/CoreTests.swift')
    writer = '    private var settingsWriter:' + between(store, '    private var settingsWriter:', '    @Published var settings:')
    observer = between(store, '        didSet {\n            do {\n                let encoded = try JSONEncoder().encode(settings)', '            if oldValue.proMode != settings.proMode')
    observer = '            do {\n                let encoded = try JSONEncoder().encode(settings)' + observer
    store_init = '    init(navigationTestSettings:' + between(store, '    init(navigationTestSettings:', '    #endif')
    apple_init = '    init(navigationTestSigner:' + between(apple, '    init(navigationTestSigner:', '    #endif')
    container_getter = between(container, '@MainActor\nenum AppContainer {', '    private static let live:')
    scope = '        let previousStore = AppContainer.navigationTestStore' + between(core, '        let previousStore = AppContainer.navigationTestStore', '        XCTAssertTrue(AppContainer.shared === store)')
    doubles = r'''
import Foundation
struct ToolSettings: Encodable { var proMode = false }
final class SAPSigner {}
final class DownloadManager {
    init(previewJobs: [Int]) { precondition(previewJobs.isEmpty) }
    func configure(_ settings: ToolSettings) { fatalError("Real download configuration must not run") }
}
final class PackageFileRemovalStore {
    init(supportDirectory: URL, sweepOnInit: Bool) { precondition(!sweepOnInit) }
}
enum LocalResources {
    static let settings = "settings"
    static let defaults = Defaults()
    final class Defaults {
        var writes = 0
        func set(_ data: Data, forKey: String) { writes += 1 }
    }
}
@MainActor final class AppleService {
    let signer: SAPSigner
    init(signer: SAPSigner) { fatalError("Real account constructor must not run") }
'''
    native = doubles + apple_init + r'''
}
@MainActor final class ToolStore {
    let signer = SAPSigner()
    let downloads: DownloadManager
    let packageFileRemovals: PackageFileRemovalStore
    private var configuresDownloads = true
    lazy var apple = AppleService(signer: signer)
    let cacheWrites = DispatchQueue(label: "navigation-isolation-check")
    var errorMessage: String?
    var visualPreview = false
''' + writer + '\n    var settings: ToolSettings { didSet {\n' + observer + '\n    } }\n' + store_init + r'''
    func prepareVisualPreview() { visualPreview = true }
    func flush() { cacheWrites.sync {} }
    func checkNormalWriter() { settingsWriter(Data()) }
}
enum AppText { static func text(_ text: String) -> String { text } }
@MainActor enum AppContainer {
''' + container_getter + r'''
    private static let live: ToolStore = { fatalError("Live singleton must remain uninitialized") }()
}
enum CheckError: Error { case expected }
@main struct Checks {
    @MainActor static func scoped(_ store: ToolStore, fail: Bool) throws {
''' + scope + r'''
        precondition(AppContainer.shared === store)
        if fail { throw CheckError.expected }
    }
    @MainActor static func main() throws {
        let a = ToolStore(navigationTestSettings: ToolSettings())
        let b = ToolStore(navigationTestSettings: ToolSettings())
        precondition(a.visualPreview && b.visualPreview)
        precondition(a.apple.signer === a.signer && b.apple.signer === b.signer)
        for pro in [false, true] { a.settings.proMode = pro; b.settings.proMode = pro }
        a.flush(); b.flush()
        precondition(LocalResources.defaults.writes == 0)
        precondition(AppContainer.navigationTestStore == nil)
        try scoped(a, fail: false)
        precondition(AppContainer.navigationTestStore == nil)
        do { try scoped(a, fail: true); fatalError("Expected throw") } catch CheckError.expected {}
        precondition(AppContainer.navigationTestStore == nil)
        AppContainer.navigationTestStore = a
        try scoped(b, fail: false)
        precondition(AppContainer.shared === a)
        AppContainer.navigationTestStore = nil
        // Compile and run the original persistent writer independently of the test no-op.
''' + '        let normalWrite: (Data) -> Void = ' + between(store, 'private var settingsWriter: (Data) -> Void = ', '    @Published var settings:').strip() + r'''
        normalWrite(Data())
        precondition(LocalResources.defaults.writes == 1)
        print("PASS native navigation isolation: exact test constructors, settings observer/writer, lazy container override and defer restoration (normal/throw/nested)")
    }
}
'''
    with tempfile.TemporaryDirectory(prefix='ipadn-navigation-isolation-') as directory:
        path = pathlib.Path(directory)
        helper = path / 'NavigationIsolation.swift'
        helper.write_text(native)
        executable = path / 'navigation-isolation'
        subprocess.run(['swiftc', '-parse-as-library', '-swift-version', '5', '-D', 'DEBUG',
                        str(helper), '-o', str(executable)], check=True)
        subprocess.run([str(executable)], check=True)


if __name__ == '__main__':
    if NATIVE_AUTHENTICATION:
        run_native_authentication_checks()
        run_native_navigation_isolation_checks()
    unittest.main(verbosity=2)
