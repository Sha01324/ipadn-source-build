import SwiftUI

/// A live view of verified decrypted outputs; rows open the owning attempt.
struct DecryptedIPAsView: View {
    @ObservedObject private var records = DecryptRecordStore.shared
    @ObservedObject private var presentation = FairPlayPresentation.shared
    @Environment(\.packageNavigation) private var navigation

    private var outputs: [(DecryptRecord, URL)] {
        records.records.compactMap { record in
            guard DecryptOutcomeStyle(record) == .success,
                  let file = presentation.currentOutput(record),
                  FileManager.default.fileExists(atPath: file.path),
                  let identity = record.outputIdentity,
                  PackageOutputPolicy.matches(identity, url: file) else { return nil }
            return (record, file)
        }.sorted { ($0.0.finishedAt ?? $0.0.startedAt) > ($1.0.finishedAt ?? $1.0.startedAt) }
    }

    var body: some View {
        List {
            if outputs.isEmpty {
                Section { EmptyState(title: "暂无已解密 IPA", message: "成功解密且产物仍有效的 IPA 会显示在这里。", symbol: "lock.open") }
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(outputs, id: \.0.id) { record, file in
                        Button { navigation.push(.record(record.id)) } label: {
                            HStack(spacing: 12) {
                                PackageLibraryRow(
                                    name: PackageStage.displayName(record.appName),
                                    icon: records.iconURL(for: record),
                                    metadata: metadata(record, file: file),
                                    status: "已解密",
                                    symbol: "checkmark.circle.fill",
                                    color: .green,
                                    iconSize: 48,
                                    isTestFlight: record.isTestFlight == true
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RevealRowButtonStyle())
                        .accessibilityIdentifier("decrypted-ipa.\(record.id.uuidString)")
                    }
                } footer: {
                    Text("仅显示当前仍存在且通过产物身份核验的成功结果。此页不直接删除文件。")
                }
            }
        }
        .toolPage()
        .navigationTitle("已解密 IPA")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func metadata(_ record: DecryptRecord, file: URL) -> String {
        let version = (record.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let time = (record.finishedAt ?? record.startedAt).formatted(date: .abbreviated, time: .shortened)
        let size = Int64(clamping: (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0).byteLabel
        return ([version.isEmpty ? nil : "v\(version)", time, size].compactMap { $0 }).joined(separator: " · ")
    }
}
