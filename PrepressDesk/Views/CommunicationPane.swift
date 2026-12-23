import SwiftUI
import AppKit

/// Multiple customer / colleague send-back records, stored in job.json.
/// Legacy single send-back fields are migrated into this list on decode.
struct CommunicationPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore

    private struct Draft: Identifiable, Equatable {
        var id: UUID
        var direction: String
        var note: String
        var createdAt: Date
    }

    @State private var drafts: [Draft] = []
    @State private var newNote = ""
    @State private var newDirection: CommunicationEntry.Direction = .client
    @State private var actionError: String?
    @State private var loadedBase: Job?
    @State private var reviewStatus: ClientReviewStatus = .none
    @State private var reviewNote = ""
    @State private var reviewMessage: String?
    @State private var reviewError: String?
    @State private var exportingPack = false
    @FocusState private var focusedID: UUID?

    var body: some View {
        Group {
            if let job = store.jobs.first(where: { $0.id == jobID }) {
                content(job)
            } else {
                Text("这张工单已经不在库里")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: jobID, initial: true) { _, _ in load() }
        .onChange(of: focusedID) { old, _ in
            if old != nil { commitAll() }
        }
    }

    private func content(_ job: Job) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                reviewCard(job)
                if let actionError {
                    Text(actionError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                addCard
                if drafts.isEmpty {
                    Text("还没有回传记录。在上面选好对象、填写内容后点「添加记录」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                } else {
                    ForEach(drafts) { draft in
                        recordCard(draft)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func reviewCard(_ job: Job) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label("客户审稿", systemImage: "checkmark.seal")
                        .font(.headline)
                    Spacer()
                    if let updated = job.clientReviewUpdatedAt {
                        Text("更新于 \(FileDateText.string(from: updated))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("本地导出只读审稿包发给客户，回传后在下面记录状态与意见。不会上传任何文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("审稿状态", selection: $reviewStatus) {
                    ForEach(ClientReviewStatus.allCases, id: \.self) { status in
                        Text(status.title).tag(status)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: reviewStatus) { _, new in
                    // 切换状态立即保存，备注单独保存。
                    guard store.jobs.first(where: { $0.id == jobID })?.clientReviewStatus != new else { return }
                    saveReviewStatus()
                }
                TextField("审稿备注（如客户确认的改稿点）", text: $reviewNote)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    Button("保存备注") { saveReviewStatus() }
                        .disabled(reviewNote == job.clientReviewNote && reviewStatus == job.clientReviewStatus)
                    Spacer()
                    if exportingPack {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        exportReviewPack()
                    } label: {
                        Label("导出只读审稿包…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(exportingPack)
                }
                if let reviewError {
                    Text(reviewError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if let reviewMessage {
                    Text(reviewMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(4)
        }
    }

    private func saveReviewStatus() {
        do {
            try store.setClientReview(jobID: jobID, status: reviewStatus, note: reviewNote)
            reviewError = nil
            reviewMessage = "审稿状态已保存：\(reviewStatus.title)"
        } catch {
            reviewError = "保存失败：\(error.localizedDescription)"
        }
    }

    private func exportReviewPack() {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        let spec = store.printSpec(for: job.customer)
        let checks = store.preflightChecks
        var issuesByAsset: [UUID: [PreflightIssue]] = [:]
        for asset in job.assets where PDFPreflight.isPDF(fileName: asset.fileName) {
            if let issues = store.preflightIssues(for: asset, customer: job.customer) {
                issuesByAsset[asset.id] = issues
            }
        }
        let rules = store.slotRules
        let dxfTargets: [(id: UUID, url: URL)] = job.assets.compactMap { asset in
            guard (asset.fileName as NSString).pathExtension.lowercased() == "dxf" else { return nil }
            guard let url = store.storedItemURL(job: job, slot: asset.slot, relativePath: asset.fileName) else { return nil }
            return (asset.id, url)
        }
        let jobSnapshot = job
        exportingPack = true
        reviewError = nil
        reviewMessage = nil
        Task {
            let dxfSummaries = await Task.detached(priority: .utility) { () -> [UUID: IntakeDXFSummary] in
                var result: [UUID: IntakeDXFSummary] = [:]
                for target in dxfTargets {
                    if let summary = IntakeClassifier.classify(
                        fileURL: target.url,
                        fileName: target.url.lastPathComponent,
                        rules: rules
                    ).dxfSummary {
                        result[target.id] = summary
                    }
                }
                return result
            }.value
            let text = ReviewPack.build(
                job: jobSnapshot,
                spec: spec,
                checks: checks,
                issuesByAsset: issuesByAsset,
                dxfByAsset: dxfSummaries
            )
            exportingPack = false
            let panel = NSSavePanel()
            panel.title = "导出只读审稿包"
            panel.nameFieldStringValue = "\(Self.fileSafe(jobSnapshot.shortLabel.isEmpty ? jobSnapshot.title : jobSnapshot.shortLabel))-审稿包.md"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                try store.markReviewPackExported(jobID: jobID, fileName: url.lastPathComponent)
                if let refreshed = store.jobs.first(where: { $0.id == jobID }) {
                    reviewStatus = refreshed.clientReviewStatus
                    reviewNote = refreshed.clientReviewNote
                }
                load()
                reviewMessage = "已导出审稿包：\(url.lastPathComponent)，并记入沟通记录。"
                reviewError = nil
            } catch {
                reviewError = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private static func fileSafe(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "工单" : cleaned
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("沟通记录")
                .font(.headline)
            Text("每次沟通都可以单独记一条，随工单保存在 job.json。沟通记录不影响完成。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var addCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Picker("对象", selection: $newDirection) {
                        Text("客户回传").tag(CommunicationEntry.Direction.client)
                        Text("同事回传").tag(CommunicationEntry.Direction.colleague)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Spacer()
                    Button("添加记录") { addRecord() }
                        .disabled(newNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                TextEditor(text: $newNote)
                    .font(.body)
                    .frame(minHeight: 50)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    }
                    .accessibilityLabel("回传内容")
            }
            .padding(4)
        }
    }

    @ViewBuilder
    private func recordCard(_ draft: Draft) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(
                        draft.direction == "client" ? "客户回传" : "同事回传",
                        systemImage: draft.direction == "client" ? "arrow.left.circle" : "arrow.right.circle"
                    )
                    .font(.headline)
                    .foregroundStyle(draft.direction == "client" ? .blue : .purple)
                    Text(FileDateText.string(from: draft.createdAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(role: .destructive) { deleteRecord(draft.id) } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                TextEditor(text: noteBinding(for: draft.id))
                    .font(.body)
                    .frame(minHeight: 50)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    }
                    .focused($focusedID, equals: draft.id)
                    .accessibilityLabel("回传记录内容")
            }
            .padding(4)
        }
    }

    private func noteBinding(for id: UUID) -> Binding<String> {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else {
            return .constant("")
        }
        return Binding(
            get: { drafts[index].note },
            set: { drafts[index].note = $0 }
        )
    }

    private func load() {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        loadedBase = job
        drafts = job.communications.map {
            Draft(id: $0.id, direction: $0.direction, note: $0.note, createdAt: $0.createdAt)
        }
        reviewStatus = job.clientReviewStatus
        reviewNote = job.clientReviewNote
        reviewMessage = nil
        reviewError = nil
        newNote = ""
        actionError = nil
    }

    private func addRecord() {
        let note = newNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        drafts.append(Draft(
            id: UUID(),
            direction: newDirection.rawValue,
            note: note,
            createdAt: Date()
        ))
        newNote = ""
        commitAll()
    }

    private func deleteRecord(_ id: UUID) {
        drafts.removeAll { $0.id == id }
        commitAll()
    }

    private func commitAll() {
        guard var job = store.jobs.first(where: { $0.id == jobID }) else { return }
        job.communications = drafts.map {
            CommunicationEntry(id: $0.id, direction: $0.direction, note: $0.note, createdAt: $0.createdAt)
        }
        do {
            let saved = try store.save(job, basedOn: loadedBase)
            loadedBase = saved
            actionError = nil
            // 其他窗口在编辑期间追加了记录：合并后刷新列表，避免下次覆盖掉它们。
            let merged = saved.communications.map {
                Draft(id: $0.id, direction: $0.direction, note: $0.note, createdAt: $0.createdAt)
            }
            if merged != drafts { drafts = merged }
        } catch {
            actionError = error.localizedDescription
        }
    }
}
