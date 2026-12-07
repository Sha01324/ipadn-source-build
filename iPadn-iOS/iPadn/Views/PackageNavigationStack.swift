import SwiftUI

/// A sheet owns its routes; task/history state remains shared, navigation does not.
struct PackageNavigationStack<Content: View>: View {
    @State private var path = NavigationPath()
    @ViewBuilder var content: () -> Content

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .navigationDestination(for: PackageRoute.self) { route in
                    switch route {
                    case .source(let id): PackageSourceDetailView(jobID: id)
                    case .record(let id): DecryptDetailView(recordID: id)
                    case .file(let url): PackageSourceDetailView(file: url)
                    case .unlinked(let url): UnlinkedPackageView(url: url)
                    case .history: DecryptHistoryView()
                    case .options: DecryptOptionsView()
                    case .help: DecryptHelpView()
                    case .log(let id): DecryptLogView(recordID: id)
                    }
                }
        }
        .environment(\.packageNavigation, PackageNavigation(isLocal: true, pushRoute: { path.append($0) }))
    }
}

struct PackageNavigation {
    var isLocal = false
    var pushRoute: ((PackageRoute) -> Void)?

    @MainActor func push(_ route: PackageRoute) {
        if let pushRoute { pushRoute(route) }
        else { FairPlayPresentation.shared.push(route) }
    }
}

private struct PackageNavigationKey: EnvironmentKey {
    static let defaultValue = PackageNavigation()
}

extension EnvironmentValues {
    var packageNavigation: PackageNavigation {
        get { self[PackageNavigationKey.self] }
        set { self[PackageNavigationKey.self] = newValue }
    }
}

/// Standalone/TestFlight result flow uses the same stack owner as downloads.
struct StandaloneIPADecryptView: View {
    let recordID: UUID
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        PackageNavigationStack {
            DecryptDetailView(recordID: recordID)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}
