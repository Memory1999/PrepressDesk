import SwiftUI
import AppKit

enum MapBranch: Hashable {
    case slot(Slot)
    case communication
    case preflight
    case links
}

private enum EditorField: Hashable {
    case title, order, quantity, material, note
}

private struct PendingRemoval: Identifiable {
    let id = UUID()
    var assetIDs: [UUID]
    var folders: [String]
    var slot: Slot
}

struct JobMapView: View {
    let jobID: UUID
    @ObservedObject var importSession: ImportSession
    @EnvironmentObject private var store: LibraryStore

    @State private var selectedBranch: MapBranch = .slot(.incoming)
    @State private var customer = ""
    @State private var orderNumber = ""
    @State private var title = ""
    @State private var quantity = ""
    @State private var material = ""
    @State private var hasDueDate = false
    @State private var dueDate = Date()
    @State private var note = ""
    @State private var linkTitle = ""
    @State private var linkURL = ""
    @State private var linkNote = ""
    @State private var actionError: String?
    @State private var showingFinishChecklist = false
    @State private var pendingRemoval: PendingRemoval?
    @State private var headerTargeted = false
    @State private var targetedBranch: MapBranch?
    @State private var editorJobID: UUID?
    @State private var appliedReveal = -1
    @State private var specTask: Task<Void, Never>?
    @State private var fileQuery = ""
    @State private var fileTypeFilter = ""
    @State private var editorBase: Job?
    @FocusState private var focusedField: EditorField?
    private let branches: [MapBranch] = [
        .slot(.incoming),
        .slot(.workOrder),
        .slot(.dieLine),
        .slot(.process),
        .slot(.output),
        .preflight,
        .communication,
        .links
    ]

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
        .onChange(of: jobID, initial: true) { _, current in
            if let editorJobID, editorJobID != current {
                flush(jobID: editorJobID)
            }
            let switched = editorJobID != current
            editorJobID = current
            loadEditor()
            applyReveal(resetToIncoming: switched)
            if switched {
                // 栏目内搜索属于上一张工单；不要带到下一单造成“文件凭空消失”的错觉。
                fileQuery = ""
                fileTypeFilter = ""
                store.clearSaveNotice()
            }
        }
        .onChange(of: store.reveal) { _, _ in
            applyReveal(resetToIncoming: false)
        }
        .onChange(of: store.jobs.first(where: { $0.id == jobID })?.title ?? "") { _, newValue in
            guard title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            guard !newValue.isEmpty else { return }
            title = newValue
        }
        .onChange(of: focusedField) { old, _ in
            guard editorJobID == jobID else { return }
            switch old {
            case .title, .order:
                commitIdentity(jobID: jobID)
            case .quantity, .material, .note:
                commitSpecNow()
            case nil:
                break
            }
        }
        .onChange(of: quantity) { _, _ in scheduleSpec() }
        .onChange(of: material) { _, _ in scheduleSpec() }
        .onChange(of: note) { _, _ in scheduleSpec() }
        .onChange(of: dueDate) { _, _ in
            guard hasDueDate else { return }
            commitSpec(jobID: jobID)
        }
        .onDisappear {
            if let editorJobID {
                flush(jobID: editorJobID)
            }
        }
        .confirmationDialog(removalTitle, isPresented: removalPresented, titleVisibility: .visible) {
            Button("移除", role: .destructive) { performRemoval() }
            Button("取消", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("文件会移到废纸篓。")
        }
        .sheet(isPresented: $showingFinishChecklist) {
            FinishChecklistSheet(
                jobLabel: store.jobs.first(where: { $0.id == jobID })?.shortLabel ?? "",
                gaps: store.jobs.first(where: { $0.id == jobID })?.gaps.map(\.title) ?? [],
                onConfirm: { markComplete() }
            )
        }
    }

    private var removalPresented: Binding<Bool> {
        Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        )
    }

    private var removalTitle: String {
        let count = pendingRemoval?.assetIDs.count ?? 0
        if count <= 1 { return "移除这个文件？" }
        return "移除这 \(count) 个文件？"
    }

    private func content(_ job: Job) -> some View {
        VStack(spacing: 0) {
            header(job)
            if let actionError {
                Text(actionError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let notice = store.lastSaveNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack(spacing: 0) {
                branchColumn(job)
                    .frame(width: 196)
                    .frame(maxHeight: .infinity, alignment: .top)
                Divider()
                filePane(job)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            if let message = store.activityMessage {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(message)
                        .font(.callout)
                    if let progress = store.activityProgress {
                        ProgressView(value: progress)
                            .frame(width: 120)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func header(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    identity
                    Spacer(minLength: 12)
                    actions(job)
                }
                VStack(alignment: .leading, spacing: 8) {
                    identity
                    actions(job)
                }
            }
            specLine
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) {
            if headerTargeted {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .onDrop(of: [.fileURL, .folder], isTargeted: $headerTargeted) { providers in
            acceptProviders(providers, slot: nil)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("未命名", text: $title)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .focused($focusedField, equals: .title)
                .onSubmit { commitIdentity(jobID: jobID) }
            CustomerField(
                text: $customer,
                libraryNames: store.jobs.map(\.customer),
                defaultCustomer: store.defaultCustomer,
                prompt: "客户",
                plain: true,
                onSubmit: { commitIdentity(jobID: jobID) },
                onPick: { name in
                    customer = name
                    commitIdentity(jobID: jobID, customer: name)
                },
                onFocusChange: { focused in
                    if !focused { commitIdentity(jobID: jobID) }
                },
                focusRequest: store.focusCustomerRequest
            )
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actions(_ job: Job) -> some View {
        ViewThatFits(in: .horizontal) {
            actionRow(job)
            VStack(alignment: .leading, spacing: 6) {
                actionRow(job)
            }
        }
    }

    private func actionRow(_ job: Job) -> some View {
        HStack(spacing: 8) {
            toggleButton("加急", on: job.isRush, tint: .orange) {
                toggleRush(job)
            }
            .help(job.isRush ? "取消加急" : "标为加急")
            toggleButton("不需要刀线", on: job.waiveDieLine, tint: .accentColor) {
                toggleWaiver(job, dieLine: !job.waiveDieLine, process: nil)
            }
            toggleButton("不需要做工艺", on: job.waiveProcess, tint: .accentColor) {
                toggleWaiver(job, dieLine: nil, process: !job.waiveProcess)
            }
            if job.canFinish {
                Text("可以完成了")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if job.completedAt == nil, !job.gaps.isEmpty {
                Text(job.gapSummary)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            if job.completedAt != nil {
                CompletedBadge()
            }
            Button("完成") { showingFinishChecklist = true }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(job.completedAt != nil || !job.gaps.isEmpty)
                .help(job.gaps.isEmpty ? "标记完成" : "还缺：\(job.gapSummary)")
        }
    }

    private var specLine: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                specField("单号", text: $orderNumber, field: .order, width: 120)
                specField("数量", text: $quantity, field: .quantity, width: 72)
                HStack(spacing: 4) {
                    Text("材质").foregroundStyle(.secondary)
                    MaterialField(
                        text: $material,
                        width: 120,
                        onSubmit: { commitSpecNow() }
                    )
                }
                dueControl
                specField("备注", text: $note, field: .note, width: 220)
            }
            .controlSize(.small)
        }
    }

    private func specField(_ label: String, text: Binding<String>, field: EditorField, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .foregroundStyle(.secondary)
            TextField("", text: text, prompt: Text("选填"))
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
                .focused($focusedField, equals: field)
                .onSubmit {
                    if field == .order {
                        commitIdentity(jobID: jobID)
                    } else {
                        commitSpecNow()
                    }
                }
        }
    }

    private var dueControl: some View {
        HStack(spacing: 4) {
            Text("交期")
                .foregroundStyle(.secondary)
            if hasDueDate {
                DatePicker("交期", selection: $dueDate, displayedComponents: .date)
                    .labelsHidden()
                    .datePickerStyle(.field)
                Button {
                    hasDueDate = false
                    commitSpec(jobID: jobID)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("清除交期")
            } else {
                Button("未填") {
                    hasDueDate = true
                    commitSpec(jobID: jobID)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func toggleButton(_ title: String, on: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        if on {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .accessibilityAddTraits(.isSelected)
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
        }
    }

    private func branchColumn(_ job: Job) -> some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(branches, id: \.self) { branch in
                    branchRow(branch, job: job)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func branchRow(_ branch: MapBranch, job: Job) -> some View {
        let info = presentation(for: branch, job: job)
        let selected = selectedBranch == branch
        let targeted = targetedBranch == branch
        return Button {
            selectedBranch = branch
        } label: {
            HStack(spacing: 8) {
                Image(systemName: info.symbol)
                    .font(.body)
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(info.title)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(info.status)
                    .font(.callout)
                    .foregroundStyle(info.warning ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(rowFill(selected: selected, targeted: targeted))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(info.title)，\(info.status)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onDrop(of: [.fileURL, .folder], isTargeted: dropBinding(branch)) { providers in
            guard let slot = slot(for: branch) else { return false }
            selectedBranch = branch
            return acceptProviders(providers, slot: slot)
        }
    }

    private func rowFill(selected: Bool, targeted: Bool) -> Color {
        if targeted { return Color.accentColor.opacity(0.28) }
        if selected { return Color.accentColor.opacity(0.18) }
        return Color.clear
    }

    @ViewBuilder
    private func filePane(_ job: Job) -> some View {
        switch selectedBranch {
        case .slot(.process):
            ProcessFileSplit(job: job) {
                slotPane(.process, job: job)
            }
            .environmentObject(store)
        case .slot(let slot):
            slotPane(slot, job: job)
        case .preflight:
            PreflightPane(jobID: job.id)
                .environmentObject(store)
        case .communication:
            CommunicationPane(jobID: job.id)
                .environmentObject(store)
        case .links:
            linksPane(job)
        }
    }

    private func slotPane(_ slot: Slot, job: Job) -> some View {
        let assets = job.assets.filter { $0.slot == slot }
        let waived = (slot == .process && job.waiveProcess) || (slot == .dieLine && job.waiveDieLine)
        return VStack(alignment: .leading, spacing: 0) {
            if slot == .process && job.waiveProcess {
                waiverLine("不需要做工艺")
            } else if slot == .dieLine && job.waiveDieLine {
                waiverLine("不需要刀线")
            }
            if slot == .dieLine {
                DieLineSummaryBar(job: job, assets: assets)
                    .environmentObject(store)
            }
            if slot != .process || !assets.isEmpty || !fileQuery.isEmpty || !fileTypeFilter.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("在当前栏目搜索文件名", text: $fileQuery)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                    Picker("类型", selection: $fileTypeFilter) {
                        Text("全部类型").tag("")
                        ForEach(["pdf", "ai", "psd", "cdr", "eps", "jpg", "jpeg", "png", "docx", "xlsx", "zip", "7z", "rar"], id: \.self) { ext in
                            Text(ext.uppercased()).tag(ext)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 118)
                    if !fileQuery.isEmpty || !fileTypeFilter.isEmpty {
                        Button("清除") {
                            fileQuery = ""
                            fileTypeFilter = ""
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }

            ZStack {
                SlotFileBrowser(
                    job: job,
                    slot: slot,
                    urlForPath: { path in
                        store.storedItemURL(job: job, slot: slot, relativePath: path)
                    },
                    slotRoot: store.slotRootURL(job: job, slot: slot),
                    query: fileQuery,
                    typeFilter: fileTypeFilter,
                    directoryRevision: store.directoryRevision,
                    onMove: { nodes, destination in
                        moveNodes(nodes, from: slot, to: destination)
                    },
                    onDelete: { nodes in
                        requestDelete(nodes, slot: slot, job: job)
                    },
                    onRename: { node, newName in
                        renameNode(node, in: slot, to: newName)
                    },
                    onUnzip: { node in
                        unzipNode(node, in: slot)
                    },
                    onDropURLs: { urls in
                        applyResolved(urls: urls, tokens: [], slot: slot)
                    },
                    onCreateFolder: { name, parent in
                        do {
                            try store.createFolder(jobID: jobID, slot: slot, parentPath: parent, name: name)
                            actionError = nil
                        } catch { actionError = error.localizedDescription }
                    },
                    onCreateDocument: { name, parent, kind in
                        do {
                            try store.createDocument(
                                jobID: jobID, slot: slot, parentPath: parent, name: name, kind: kind
                            )
                            actionError = nil
                        } catch { actionError = error.localizedDescription }
                    },
                    onTypeFilter: { text in
                        fileQuery = text
                    }
                )
                let searching = !fileQuery.isEmpty || !fileTypeFilter.isEmpty
                let noMatches = FileSearchMatch.noMatches(
                    fileNames: assets.map(\.fileName),
                    query: fileQuery,
                    typeFilter: fileTypeFilter
                )
                if assets.isEmpty && !waived && !searching {
                    VStack(spacing: 6) {
                        Text("这个栏目还没有文件")
                            .foregroundStyle(.secondary)
                        Text("把文件拖到这里")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                    }
                    .allowsHitTesting(false)
                } else if noMatches {
                    VStack(spacing: 8) {
                        Text("没有匹配的文件")
                            .foregroundStyle(.secondary)
                        Button("清除搜索") {
                            fileQuery = ""
                            fileTypeFilter = ""
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func waiverLine(_ text: String) -> some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    private func linksPane(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("链接")
                .font(.headline)
            if job.links.isEmpty {
                Text("还没有链接")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(job.links) { link in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.title.isEmpty ? link.urlString : link.title)
                                .lineLimit(1)
                            Text(link.urlString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .textSelection(.enabled)
                            if !link.note.isEmpty {
                                Text(link.note)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("打开") { store.openLink(link) }
                        Button("删除", role: .destructive) {
                            do {
                                try store.deleteLink(jobID: job.id, linkID: link.id)
                                actionError = nil
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                    }
                }
            }
            Divider()
            TextField("标题", text: $linkTitle)
                .textFieldStyle(.roundedBorder)
            TextField("网址", text: $linkURL)
                .textFieldStyle(.roundedBorder)
            TextField("备注", text: $linkNote)
                .textFieldStyle(.roundedBorder)
            Button("添加") { addLink(job) }
                .disabled(linkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func dropBinding(_ branch: MapBranch) -> Binding<Bool> {
        Binding(
            get: { targetedBranch == branch },
            set: { isTargeted in
                if isTargeted {
                    targetedBranch = branch
                } else if targetedBranch == branch {
                    targetedBranch = nil
                }
            }
        )
    }

    private func acceptProviders(_ providers: [NSItemProvider], slot: Slot?) -> Bool {
        guard !providers.isEmpty else { return false }
        Task {
            var tokens: [String] = []
            var urls: [URL] = []
            for provider in providers {
                if let token = await DropReader.internalToken(from: provider), AssetDrag.parse(token) != nil {
                    tokens.append(token)
                    continue
                }
                if let url = await DropReader.fileURLs(from: [provider]).first {
                    urls.append(url)
                }
            }
            applyResolved(urls: urls, tokens: tokens, slot: slot)
        }
        return true
    }

    private func applyResolved(urls: [URL], tokens: [String], slot: Slot?) {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        var moves: [AssetDrag.Payload] = []
        for token in tokens {
            guard let payload = AssetDrag.parse(token) else { continue }
            if payload.jobID != job.id {
                actionError = "只能在同一张工单里移动"
                continue
            }
            moves.append(payload)
        }
        var imports: [URL] = []
        for url in urls {
            if let token = InternalDragBoard.token(for: url), let payload = AssetDrag.parse(token) {
                if payload.jobID != job.id {
                    actionError = "只能在同一张工单里移动"
                } else {
                    moves.append(payload)
                }
                continue
            }
            if let hit = store.libraryHit(for: url, in: job) {
                switch hit {
                case .file(_, let assetID):
                    moves.append(.file(jobID: job.id, assetID: assetID))
                case .folder(let from, let path):
                    moves.append(.folder(jobID: job.id, slot: from, relativePath: path))
                case .insideLibrary:
                    if slot == nil {
                        actionError = "请拖到工单、来稿、刀线、工艺或输出"
                    }
                }
            } else {
                imports.append(url)
            }
        }
        let coalesced = coalesce(moves, job: job)
        if !coalesced.isEmpty {
            guard let slot else {
                actionError = "请拖到工单、来稿、刀线、工艺或输出"
                return
            }
            performMoves(coalesced, to: slot)
        }
        guard !imports.isEmpty else { return }
        Task {
            _ = await importSession.stageAsync(
                urls: imports,
                preferredJobID: job.id,
                preferredSlot: slot,
                store: store
            )
        }
    }

    private func performMoves(_ payloads: [AssetDrag.Payload], to slot: Slot) {
        do {
            for payload in payloads {
                switch payload {
                case .file(_, let assetID):
                    try store.moveAsset(jobID: jobID, assetID: assetID, to: slot)
                case .folder(_, let from, let path):
                    try store.moveFolder(jobID: jobID, from: from, relativeFolder: path, to: slot)
                }
            }
            actionError = nil
            selectedBranch = .slot(slot)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func coalesce(_ payloads: [AssetDrag.Payload], job: Job) -> [AssetDrag.Payload] {
        var folders: [AssetDrag.Payload] = []
        var files: [AssetDrag.Payload] = []
        var seenFiles = Set<UUID>()
        var seenFolders = Set<String>()
        for payload in payloads {
            switch payload {
            case .file(_, let id):
                if seenFiles.insert(id).inserted { files.append(payload) }
            case .folder(_, let slot, let path):
                let key = "\(slot.rawValue)|\(path)"
                if seenFolders.insert(key).inserted { folders.append(payload) }
            }
        }
        let folderList = folders
        folders = folders.filter { payload in
            guard case .folder(_, let slot, let path) = payload else { return true }
            return !folderList.contains { other in
                guard case .folder(_, let otherSlot, let otherPath) = other else { return false }
                return otherSlot == slot && path != otherPath && path.hasPrefix(otherPath + "/")
            }
        }
        files = files.filter { payload in
            guard case .file(_, let id) = payload,
                  let asset = job.assets.first(where: { $0.id == id }) else { return false }
            return !folders.contains { folder in
                guard case .folder(_, let slot, let path) = folder else { return false }
                return asset.slot == slot && asset.fileName.hasPrefix(path + "/")
            }
        }
        return folders + files
    }

    private func moveNodes(_ nodes: [FileNode], from source: Slot, to destination: Slot) {
        var payloads: [AssetDrag.Payload] = []
        for node in nodes {
            if node.isFolder {
                payloads.append(.folder(jobID: jobID, slot: source, relativePath: node.relativePath))
            } else if let assetID = node.assetID {
                payloads.append(.file(jobID: jobID, assetID: assetID))
            }
        }
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        performMoves(coalesce(payloads, job: job), to: destination)
    }

    private func unzipNode(_ node: FileNode, in slot: Slot) {
        guard let assetID = node.assetID else { return }
        Task {
            var password: String? = nil
            var attempts = 0
            while true {
                do {
                    let count = try await store.unzipAssetInBackground(jobID: jobID, assetID: assetID, password: password)
                    actionError = nil
                    selectedBranch = .slot(slot)
                    if count == 0 {
                        actionError = "压缩包里没有新文件可放入"
                    }
                    return
                } catch LibraryError.passwordRequired {
                    guard attempts < 3,
                          let typed = promptArchivePassword(name: node.name, failed: attempts > 0) else {
                        actionError = "已跳过解压，原压缩包仍保留在库中"
                        return
                    }
                    attempts += 1
                    password = typed
                } catch {
                    actionError = error.localizedDescription
                    return
                }
            }
        }
    }

    private func promptArchivePassword(name: String, failed: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = "压缩包需要密码"
        alert.informativeText = failed
            ? "「\(name)」密码不正确，请重新输入（最多 3 次）。"
            : "「\(name)」已加密，请输入解压密码。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "跳过")
        let field = NSSecureTextField(string: "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func renameNode(_ node: FileNode, in slot: Slot, to newName: String) {
        do {
            try store.renameNode(
                jobID: jobID,
                slot: slot,
                relativePath: node.relativePath,
                newName: newName
            )
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func requestDelete(_ nodes: [FileNode], slot: Slot, job: Job) {
        var ids = Set<UUID>()
        var folders: [String] = []
        func collect(_ node: FileNode) {
            if let id = node.assetID { ids.insert(id) }
            node.children.forEach(collect)
        }
        for node in nodes {
            if node.isFolder { folders.append(node.relativePath) }
            collect(node)
        }
        if ids.isEmpty {
            for folder in folders {
                let prefix = folder + "/"
                for asset in job.assets where asset.slot == slot && asset.fileName.hasPrefix(prefix) {
                    ids.insert(asset.id)
                }
            }
        }
        guard !ids.isEmpty || !folders.isEmpty else { return }
        pendingRemoval = PendingRemoval(assetIDs: Array(ids), folders: folders, slot: slot)
    }

    private func performRemoval() {
        guard let pending = pendingRemoval else { return }
        do {
            try store.deleteSelection(
                jobID: jobID,
                slot: pending.slot,
                assetIDs: pending.assetIDs,
                folders: pending.folders
            )
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
        pendingRemoval = nil
    }

    private func loadEditor() {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        editorBase = job
        customer = job.customer
        orderNumber = job.orderNumber
        title = job.title
        quantity = job.quantity
        material = job.material
        hasDueDate = job.dueDate != nil
        dueDate = job.dueDate ?? Date()
        note = job.note
    }

    private func scheduleSpec() {
        guard editorJobID == jobID else { return }
        specTask?.cancel()
        let id = jobID
        specTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            commitSpec(jobID: id)
        }
    }

    private func commitSpecNow() {
        specTask?.cancel()
        commitSpec(jobID: jobID)
    }

    private func flush(jobID: UUID) {
        specTask?.cancel()
        commitSpec(jobID: jobID)
        commitIdentity(jobID: jobID)
    }

    private func commitSpec(jobID id: UUID) {
        guard editorJobID == id else { return }
        guard var job = store.jobs.first(where: { $0.id == id }) else { return }
        let quantity = quantity.trimmingCharacters(in: .whitespacesAndNewlines)
        let material = material.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let due = hasDueDate ? dueDate : nil
        guard quantity != job.quantity
            || material != job.material
            || note != job.note
            || !sameDay(due, job.dueDate) else { return }
        job.quantity = quantity
        job.material = material
        job.note = note
        job.dueDate = due
        do {
            let saved = try store.save(job, basedOn: editorBase)
            let base = editorBase
            editorBase = saved
            // 别的窗口改过、本窗口没动的字段，回填到编辑区避免下次保存时显示旧值。
            if let base {
                if quantity == base.quantity, saved.quantity != self.quantity { self.quantity = saved.quantity }
                if material == base.material, saved.material != self.material { self.material = saved.material }
                if note == base.note, saved.note != self.note { self.note = saved.note }
                if sameDay(due, base.dueDate), !sameDay(saved.dueDate, self.dueDate) {
                    hasDueDate = saved.dueDate != nil
                    self.dueDate = saved.dueDate ?? Date()
                }
            }
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func commitIdentity(jobID id: UUID, customer overrideCustomer: String? = nil) {
        guard editorJobID == id else { return }
        guard var job = store.jobs.first(where: { $0.id == id }) else { return }
        let customer = (overrideCustomer ?? customer).trimmingCharacters(in: .whitespacesAndNewlines)
        let order = LibraryStore.storedOrderNumber(orderNumber)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard customer != job.customer || order != job.orderNumber || title != job.title else {
            if orderNumber != order { orderNumber = order }
            return
        }
        guard !customer.isEmpty, !title.isEmpty else {
            actionError = "请填写客户和标题"
            self.customer = job.customer
            self.orderNumber = job.orderNumber
            self.title = job.title
            return
        }
        job.customer = customer
        job.orderNumber = order
        job.title = title
        do {
            let saved = try store.save(job, basedOn: editorBase)
            editorBase = saved
            self.customer = saved.customer
            self.orderNumber = saved.orderNumber
            self.title = saved.title
            actionError = nil
        } catch {
            actionError = error.localizedDescription
            // Roll the fields back so the UI never shows a name that was not saved.
            loadEditor()
        }
    }

    private func sameDay(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            return Calendar.current.isDate(left, inSameDayAs: right)
        default:
            return false
        }
    }

    private func markComplete() {
        flush(jobID: jobID)
        do {
            try store.setCompleted(jobID: jobID, completed: true)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func toggleRush(_ job: Job) {
        flush(jobID: job.id)
        do {
            try store.setRush(jobID: job.id, isRush: !job.isRush)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func toggleWaiver(_ job: Job, dieLine: Bool?, process: Bool?) {
        flush(jobID: job.id)
        do {
            try store.setWaiver(jobID: job.id, dieLine: dieLine, process: process)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func addLink(_ job: Job) {
        let url = linkURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        let title = linkTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try store.addLink(
                jobID: job.id,
                title: title.isEmpty ? url : title,
                urlString: url,
                note: linkNote.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            linkTitle = ""
            linkURL = ""
            linkNote = ""
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyReveal(resetToIncoming: Bool) {
        if let reveal = store.reveal, reveal.jobID == jobID {
            if reveal.token != appliedReveal {
                selectedBranch = .slot(reveal.slot)
                appliedReveal = reveal.token
            }
            return
        }
        if resetToIncoming {
            selectedBranch = .slot(.incoming)
        }
    }

    private func slot(for branch: MapBranch) -> Slot? {
        if case .slot(let slot) = branch { return slot }
        return nil
    }

    private func presentation(for branch: MapBranch, job: Job) -> (title: String, symbol: String, status: String, warning: Bool) {
        switch branch {
        case .slot(.process):
            let status = job.branchStatus(for: .process)
            let warning = status == "还没有" && !job.waiveProcess
            return ("工艺", "slider.horizontal.3", status, warning)
        case .slot(let slot):
            let status = job.branchStatus(for: slot)
            let warning = Job.statusSlots.contains(slot) && status == "还没有"
            return (slot.title, symbol(for: slot), status, warning)
        case .preflight:
            let pdfCount = job.assets.filter { PDFPreflight.isPDF(fileName: $0.fileName) }.count
            return ("PDF 预检", "doc.text.magnifyingglass", pdfCount > 0 ? "\(pdfCount) 个 PDF" : "还没有", false)
        case .communication:
            return ("沟通记录", "bubble.left.and.bubble.right", job.communicationStatus, false)
        case .links:
            return ("链接", "link", job.linkStatus(count: job.links.count), false)
        }
    }

    private func symbol(for slot: Slot) -> String {
        switch slot {
        case .incoming: return "square.and.arrow.down"
        case .workOrder: return "doc.text"
        case .dieLine: return "scissors"
        case .process: return "slider.horizontal.3"
        case .output: return "printer"
        }
    }
}

/// 工艺方案占主要空间。下面的工艺文件区按文件多少自适应高度，也可以拖动调节。
private struct ProcessFileSplit<Files: View>: View {
    let job: Job
    @ViewBuilder var files: () -> Files
    @EnvironmentObject private var store: LibraryStore

    /// 0 表示跟随文件数量自动调节。用户拖过之后记住高度。
    @AppStorage("prepress.processFilePaneHeight") private var storedHeight = 0.0
    @State private var dragOrigin: CGFloat?

    private var fileCount: Int {
        job.assets.filter { $0.slot == .process }.count
    }

    var body: some View {
        GeometryReader { geo in
            let maxHeight = max(64, geo.size.height - 220)
            let height = clamped(resolvedHeight, max: maxHeight)
            VStack(spacing: 0) {
                ProcessPane(jobID: job.id)
                    .environmentObject(store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                handle(current: height, maxHeight: maxHeight)
                files()
                    .frame(height: height)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var resolvedHeight: CGFloat {
        storedHeight > 1 ? CGFloat(storedHeight) : adaptiveHeight
    }

    /// 没有文件时只留一条投放区。有文件时按行数增高，最多露出大约八行。
    private var adaptiveHeight: CGFloat {
        if fileCount == 0 { return 72 }
        let rows = min(fileCount, 8)
        return 86 + CGFloat(rows) * 24
    }

    private func clamped(_ value: CGFloat, max maxHeight: CGFloat) -> CGFloat {
        min(max(value, 56), maxHeight)
    }

    private func handle(current: CGFloat, maxHeight: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(fileCount == 0 ? "工艺文件" : "工艺文件 · \(fileCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("缩小") {
                storedHeight = Double(clamped(current - 48, max: maxHeight))
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help("缩小工艺文件区")
            Button("放大") {
                storedHeight = Double(clamped(current + 48, max: maxHeight))
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help("放大工艺文件区")
            if storedHeight > 1 {
                Button("自动") {
                    storedHeight = 0
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help("恢复按文件数量自动调节高度")
            } else {
                Text("高度随文件自动调节，可拖动")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .separatorColor).opacity(0.35))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let origin = dragOrigin ?? current
                    if dragOrigin == nil { dragOrigin = origin }
                    let next = clamped(origin - value.translation.height, max: maxHeight)
                    storedHeight = Double(next)
                }
                .onEnded { _ in
                    dragOrigin = nil
                }
        )
        .onTapGesture(count: 2) {
            storedHeight = 0
        }
        .help("向上拖动放大工艺文件区，向下拖动缩小。双击恢复自动高度。")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("调节工艺文件区高度")
    }
}
