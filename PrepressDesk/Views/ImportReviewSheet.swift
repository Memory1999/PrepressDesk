import SwiftUI

struct ImportReviewSheet: View {
    @ObservedObject var session: ImportSession
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var customer = JobDefaults.customer
    @State private var orderNumber = ""
    @State private var title = ""
    @State private var suggestedTitle = ""
    @State private var hasDueDate = false
    @State private var dueDate = Date()
    @State private var existingJobID: UUID?
    @State private var pickerAssignedItemIDs: Set<UUID> = []
    @State private var confirmationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("确认放入哪一单")
                .font(.title2.weight(.semibold))

            if needsJobChoice {
                jobChoice
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if session.items.isEmpty {
                        Text("没有待确认的文件")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(session.items) { item in
                            itemRow(item)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            if let message = confirmationError ?? session.errorMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if session.items.contains(where: { $0.status == .applying }) {
                ProgressView(value: 0)
                    .progressViewStyle(.linear)
            }

            HStack {
                if session.isApplying {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在放入文件…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Button("取消", role: .cancel) {
                    cancel()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(session.isApplying)

                Spacer()

                if hasFailures {
                    Button("重试失败项") {
                        retryFailed()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isApplying)
                } else {
                    Button("放入库") {
                        confirm()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isApplying)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 700, idealWidth: 760, minHeight: 480)
        .onAppear {
            customer = store.defaultCustomer
            applySuggestedTitle()
        }
        .onChange(of: session.items.map(\.id)) { _, _ in
            applySuggestedTitle()
        }
        .interactiveDismissDisabled(session.isApplying)
    }

    private var hasFailures: Bool {
        session.items.contains { item in
            if case .failed = item.status { return true }
            return false
        }
    }

    private var needsJobChoice: Bool {
        session.items.contains { item in
            !item.skipped && (item.jobID == nil || pickerAssignedItemIDs.contains(item.id))
        }
    }

    private var jobChoice: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("新建工单")
                    .font(.headline)

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("客户")
                        CustomerField(
                            text: $customer,
                            libraryNames: store.jobs.map(\.customer),
                            defaultCustomer: store.defaultCustomer,
                            prompt: "必填"
                        )
                    }
                    GridRow {
                        Text("单号")
                        TextField("选填", text: $orderNumber)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Text("标题")
                        TextField("必填", text: $title)
                            .textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Toggle("交期", isOn: $hasDueDate)
                            .toggleStyle(.checkbox)
                        if hasDueDate {
                            DatePicker(
                                "交期",
                                selection: $dueDate,
                                displayedComponents: .date
                            )
                            .labelsHidden()
                        } else {
                            Text("不填写")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                Picker("放进已有工单", selection: existingJobBinding) {
                    Text("不指定").tag(nil as UUID?)
                    ForEach(store.jobs, id: \.id) { job in
                        Text(jobLabel(job)).tag(Optional(job.id))
                    }
                }
                .pickerStyle(.menu)

                if store.jobs.isEmpty {
                    Text("库里还没有工单，填写上面的客户和标题即可。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
    }

    private var existingJobBinding: Binding<UUID?> {
        Binding(
            get: { existingJobID },
            set: { newValue in
                existingJobID = newValue
                let targets = session.items.filter { item in
                    !item.skipped && (item.jobID == nil || pickerAssignedItemIDs.contains(item.id))
                }
                for item in targets {
                    session.setJob(item.id, newValue)
                    if newValue == nil {
                        pickerAssignedItemIDs.remove(item.id)
                    } else {
                        pickerAssignedItemIDs.insert(item.id)
                    }
                }
            }
        )
    }

    private func itemRow(_ item: ImportSession.Item) -> some View {
        let hasDuplicate = item.duplicateJobID != nil && item.duplicateAssetID != nil

        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(item.relativePath)
                        .font(.body.weight(.medium))
                        .lineLimit(3)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                }

                if let notice = item.notice {
                    Text(notice)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if let recognition = item.recognition {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: recognition.isContentBased ? "wand.and.stars" : "sparkles")
                            .font(.caption)
                            .foregroundStyle(.blue)
                        Text("智能识别 · \(recognition.reason)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .help("置信度：\(recognition.confidenceTitle)。识别结果可在右侧更改；拖到指定栏目时以你指定的栏目为准。")
                }

                if let description = item.duplicateDescription {
                    Text(description)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if item.sameNameDifferentContent {
                    Text("同名但内容不同")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.orange)
                }

                statusLine(item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 8) {
                Picker("位置", selection: slotBinding(for: item)) {
                    ForEach(Slot.allCases, id: \.self) { slot in
                        Text(slot.title).tag(slot)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(session.isApplying || item.status.isDone)

                if hasDuplicate {
                    duplicateActions(id: item.id, skipped: item.skipped)
                        .disabled(session.isApplying || item.status.isDone)
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(rowBorder(hasDuplicate: hasDuplicate, item: item), lineWidth: 1)
        )
        .opacity(item.skipped ? 0.45 : 1)
    }

    @ViewBuilder
    private func statusLine(_ item: ImportSession.Item) -> some View {
        switch item.status {
        case .pending:
            EmptyView()
        case .applying:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                Text("正在放入…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .done:
            Label("已放入", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            Label("失败：\(message)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func duplicateActions(id: UUID, skipped: Bool) -> some View {
        Button("跳过") {
            let current = session.items.first { $0.id == id }?.skipped ?? skipped
            session.setSkipped(id, !current)
        }
        .modifier(ChoiceButtonStyle(selected: skipped))

                Button("仍然放入") {
            session.setSkipped(id, false)
        }
        .modifier(ChoiceButtonStyle(selected: !skipped))
    }

    private func slotBinding(for item: ImportSession.Item) -> Binding<Slot> {
        Binding(
            get: { session.items.first { $0.id == item.id }?.slot ?? item.slot },
            set: { session.setSlot(item.id, $0) }
        )
    }

    private func rowBorder(hasDuplicate: Bool, item: ImportSession.Item) -> Color {
        if hasDuplicate { return Color.red.opacity(0.45) }
        if item.sameNameDifferentContent || item.notice != nil { return Color.orange.opacity(0.5) }
        return Color.primary.opacity(0.08)
    }

    private func jobLabel(_ job: Job) -> String {
        let parts = [job.customer, job.orderNumber, job.title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "未命名工单" : parts.joined(separator: " ")
    }

    private func confirm() {
        guard !session.isApplying else { return }
        confirmationError = nil
        session.errorMessage = nil

        let unassigned = session.items.contains { !$0.skipped && $0.jobID == nil }
        do {
            if unassigned {
                let customerName = customer.trimmingCharacters(in: .whitespacesAndNewlines)
                var jobTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if jobTitle.isEmpty, let base = session.firstDroppedFileBaseName() {
                    jobTitle = base
                }
                guard !customerName.isEmpty, !jobTitle.isEmpty else {
                    confirmationError = "请填写客户和标题，或选择已有工单"
                    return
                }
                let job = try store.createJob(
                    customer: customerName,
                    orderNumber: orderNumber.trimmingCharacters(in: .whitespacesAndNewlines),
                    title: jobTitle,
                    dueDate: hasDueDate ? dueDate : nil
                )
                for item in session.items where !item.skipped && item.jobID == nil {
                    session.setJob(item.id, job.id)
                }
                Task {
                    do {
                        try await session.applyAsync(store: store, newJob: job)
                        dismiss()
                    } catch {
                        confirmationError = error.localizedDescription
                    }
                }
                return
            } else {
                Task {
                    do {
                        try await session.applyAsync(store: store, newJob: nil)
                        dismiss()
                    } catch {
                        confirmationError = error.localizedDescription
                    }
                }
                return
            }
        } catch {
            confirmationError = error.localizedDescription
        }
    }

    private func applySuggestedTitle() {
        guard let base = session.firstDroppedFileBaseName() else { return }
        let current = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty || current == suggestedTitle {
            suggestedTitle = base
            title = base
        }
    }

    private func retryFailed() {
        guard !session.isApplying else { return }
        confirmationError = nil
        Task {
            await session.retryFailed(store: store)
            if session.items.isEmpty {
                dismiss()
            }
        }
    }

    private func cancel() {
        guard !session.isApplying else { return }
        session.cancel()
        dismiss()
    }
}

private struct ChoiceButtonStyle: ViewModifier {
    var selected: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if selected {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}
