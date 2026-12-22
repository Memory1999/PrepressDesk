import SwiftUI

/// Multiple customer / colleague send-back records, stored in job.json.
/// Legacy single send-back fields are migrated into this list on decode.
struct CommunicationPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore

    private struct Draft: Identifiable {
        var id: UUID
        var direction: String
        var note: String
        var createdAt: Date
    }

    @State private var drafts: [Draft] = []
    @State private var newNote = ""
    @State private var newDirection: CommunicationEntry.Direction = .client
    @State private var actionError: String?
    @FocusState private var focusedID: UUID?

    var body: some View {
        Group {
            if store.jobs.contains(where: { $0.id == jobID }) {
                content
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

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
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
        drafts = job.communications.map {
            Draft(id: $0.id, direction: $0.direction, note: $0.note, createdAt: $0.createdAt)
        }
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
            try store.save(job)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }
}
