import SwiftUI

/// A sheet owns its routes; task/history state remains shared, navigation does not.
struct PackageNavigationStack<Content: View>: View {
    @State private var path = NavigationPath()
    var presentation = FairPlayPresentation.shared
    @ViewBuilder var content: () -> Content

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .navigationDestination(for: PackageRoute.self) { route in
                    switch route {
                    case .source(let id): PackageSourceDetailView(jobID: id)
                    case .record(let id): DecryptDetailView(recordID: id, presentation: presentation)
                    case .file(let url): PackageSourceDetailView(file: url)
                    case .unlinked(let url): UnlinkedPackageView(url: url)
                    case .history: DecryptHistoryView()
                    case .options: DecryptOptionsView()
                    case .help: DecryptHelpView()
                    case .log(let id): DecryptLogView(recordID: id, records: presentation.records)
                    }
                }
                .navigationDestination(for: DownloadedIPADecryptRoute.self) { route in
                    DownloadedIPADecryptView(file: route.file, job: route.job, displayName: route.displayName, presentation: presentation)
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

/// The entry and all subsequent package routes share the sheet's value path.
struct DownloadedIPADecryptRoute: Hashable {
    let file: URL
    let job: DownloadJob?
    let displayName: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.file == rhs.file && lhs.job?.id == rhs.job?.id && lhs.displayName == rhs.displayName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(file)
        hasher.combine(job?.id)
        hasher.combine(displayName)
    }
}
