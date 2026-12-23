import SwiftUI

/// Read-only DXF summary shown at the top of the 刀线 slot:
/// bounding size, units, layers, die-line layers and closed contours.
struct DieLineSummaryBar: View {
    let job: Job
    let assets: [JobAsset]
    @EnvironmentObject private var store: LibraryStore

    @State private var entries: [Entry] = []
    @State private var isLoading = false

    struct Entry: Identifiable {
        let id: UUID
        let name: String
        let summary: IntakeDXFSummary?
    }

    private var dxfAssets: [JobAsset] {
        assets.filter { ($0.fileName as NSString).pathExtension.lowercased() == "dxf" }
    }

    private var signature: String {
        dxfAssets.map { "\($0.id)|\($0.sha256)" }.joined(separator: ",")
    }

    var body: some View {
        if !dxfAssets.isEmpty {
            Group {
                if isLoading && entries.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在读取 DXF 刀线信息…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(entries) { entry in
                            summaryRow(entry)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035))
            .task(id: "\(signature)|\(job.id)") {
                await load()
            }
        }
    }

    @ViewBuilder
    private func summaryRow(_ entry: Entry) -> some View {
        if let summary = entry.summary {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "ruler")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        if let size = summary.sizeSummary {
                            Text("尺寸 \(size)")
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                        Text("封闭轮廓 \(summary.closedContourCount) · 几何实体 \(summary.geometricEntityCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("图层：\(summary.layerNames.isEmpty ? "—" : summary.layerNames.joined(separator: "、"))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    if !summary.dieLineLayers.isEmpty {
                        Text("刀线图层：\(summary.dieLineLayers.joined(separator: "、"))")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("\(entry.name)：未能解析出 DXF 摘要（二进制 DXF 或超出大小限制）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func load() async {
        let targets: [(id: UUID, name: String, url: URL)] = dxfAssets.compactMap { asset in
            guard let url = store.storedItemURL(job: job, slot: asset.slot, relativePath: asset.fileName) else {
                return nil
            }
            return (asset.id, asset.fileName, url)
        }
        let rules = store.slotRules
        isLoading = true
        let result: [Entry] = await Task.detached(priority: .utility) {
            targets.map { target in
                let summary = IntakeClassifier.classify(
                    fileURL: target.url,
                    fileName: target.name,
                    rules: rules
                ).dxfSummary
                return Entry(id: target.id, name: target.name, summary: summary)
            }
        }.value
        guard !Task.isCancelled else { return }
        entries = result
        isLoading = false
    }
}
