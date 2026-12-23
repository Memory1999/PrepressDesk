import SwiftUI

struct RootView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.openWindow) private var openWindow
    @StateObject private var importSession = ImportSession()
    @State private var showingNewJob = false
    @State private var showingLibraryManager = false
    @State private var detailTargeted = false
    @State private var sidebarTargeted = false
    @State private var jobPendingDeletion: UUID?
    @State private var jobPendingFinish: UUID?
    @State private var sidebarError: String?
    @State private var groupByCustomer = false
    @State private var collapsedCustomers: Set<String> = []
    @State private var quickFilter: QuickFilter = .none
    @State private var filterCustomer = ""
    @FocusState private var searchFocused: Bool

    private enum QuickFilter: String, CaseIterable {
        case none, incomplete, completed, alerts, rush
        var label: String {
            switch self {
            case .none: return "全部状态"
            case .incomplete: return "未完成"
            case .completed: return "已完成"
            case .alerts: return "有告警"
            case .rush: return "加急"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let loadError = store.loadError, !loadError.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(loadError)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12))
            }

            if store.libraryURL == nil {
                emptyLibrary
            } else {
                split
            }
        }
        .overlay(alignment: .bottom) {
            if let message = store.activityMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(message).font(.callout)
                    if let progress = store.activityProgress {
                        ProgressView(value: progress).frame(width: 120)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("新建工单") {
                    showingNewJob = true
                }
                .disabled(store.libraryURL == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("在访达中显示工单文件夹") {
                    store.revealSelectedJob()
                }
                .disabled(store.selectedJobID == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("选择库文件夹") {
                    store.chooseLibrary()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingLibraryManager = true
                } label: {
                    Label("库管理", systemImage: "folder.badge.gearshape")
                }
                .help("管理库里的客户文件夹和工单")
                .disabled(store.libraryURL == nil)
            }
        }
        .onChange(of: store.newJobRequest) { _, _ in
            if store.libraryURL != nil {
                showingNewJob = true
            }
        }
        .onChange(of: store.focusSearchRequest) { _, _ in
            searchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.resyncFromDiskInBackground() }
            store.refreshPreflight()
        }
        .sheet(isPresented: $importSession.isPresented, onDismiss: {
            importSession.releaseDroppedCopies()
        }) {
            ImportReviewSheet(session: importSession)
                .environmentObject(store)
        }
        .sheet(isPresented: $showingNewJob) {
            NewJobSheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $showingLibraryManager) {
            LibraryManagerView()
                .environmentObject(store)
        }
    }

    private var emptyLibrary: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("选择存放印前库的文件夹")
                .font(.title3)
            Text("文件会复制进这个文件夹，可以是网盘同步目录")
                .foregroundStyle(.secondary)
            Button("选择库文件夹") {
                store.chooseLibrary()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var split: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 248, ideal: 280, max: 380)
        } detail: {
            detail
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                TextField("搜索客户、单号、标题或文件", text: $store.searchText)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                Picker("查看", selection: $store.sidebarTab) {
                    Text("今天").tag(SidebarTab.today)
                    Text("待完成").tag(SidebarTab.incomplete)
                    Text("告警").tag(SidebarTab.alerts)
                    Text("全部").tag(SidebarTab.all)
                    Text("客户").tag(SidebarTab.customers)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()

                HStack(spacing: 6) {
                    Picker("筛选", selection: $quickFilter) {
                        ForEach(QuickFilter.allCases, id: \.self) { filter in
                            Text(filter.label).tag(filter)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)

                    Menu {
                        Button("所有客户") { filterCustomer = "" }
                        Divider()
                        ForEach(allCustomerNames, id: \.self) { name in
                            Button(name) { filterCustomer = name }
                        }
                    } label: {
                        Image(systemName: filterCustomer.isEmpty ? "building.2" : "building.2.fill")
                        Text(filterCustomer.isEmpty ? "客户" : filterCustomer)
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .frame(maxWidth: 110)

                    Toggle(isOn: $groupByCustomer) {
                        Image(systemName: "square.grid.2x2")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("按客户分组（可折叠）")
                }

                Menu {
                    ForEach(JobSortMode.allCases, id: \.self) { mode in
                        Button {
                            store.setSortMode(mode)
                        } label: {
                            Label(mode.label, systemImage: store.sortMode == mode ? "checkmark" : "")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text("排序：\(store.sortMode.label)")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("选择排序方式；选「手动排序」后可直接拖动工单")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            List(selection: selection) {
                switch store.sidebarTab {
                case .today:
                    jobList(filteredToday)
                case .incomplete:
                    jobList(filteredIncomplete)
                case .alerts:
                    jobList(filteredAlerts)
                case .all:
                    jobList(filteredAll)
                case .customers:
                    groupedJobList(filteredCustomerGroups)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if let message = emptyMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            }

            Button("新建工单") {
                showingNewJob = true
            }
            .buttonStyle(.borderedProminent)
            .padding(12)
            .frame(maxWidth: .infinity)
        }
        .confirmationDialog("删除这张工单？", isPresented: deletePresented, titleVisibility: .visible) {
            Button("删除工单", role: .destructive) {
                guard let id = jobPendingDeletion else { return }
                do {
                    try store.deleteJob(id)
                } catch {
                    sidebarError = error.localizedDescription
                }
                jobPendingDeletion = nil
            }
            Button("取消", role: .cancel) {
                jobPendingDeletion = nil
            }
        } message: {
            Text("工单文件夹会移到废纸篓。")
        }
        .alert("无法完成操作", isPresented: sidebarErrorPresented) {
            Button("好") { sidebarError = nil }
        } message: {
            Text(sidebarError ?? "")
        }
        .sheet(isPresented: finishChecklistPresented) {
            FinishChecklistSheet(
                jobLabel: store.jobs.first(where: { $0.id == jobPendingFinish })?.shortLabel ?? "",
                gaps: store.jobs.first(where: { $0.id == jobPendingFinish })?.gaps.map(\.title) ?? [],
                onConfirm: {
                    if let id = jobPendingFinish { setCompleted(id, completed: true) }
                }
            )
        }
        .overlay {
            if sidebarTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .folder], isTargeted: $sidebarTargeted) { providers in
            acceptFiles(providers, preferredJobID: nil, preferredSlot: nil)
        }
    }

    private var detail: some View {
        Group {
            if let jobID = store.selectedJobID, store.jobs.contains(where: { $0.id == jobID }) {
                JobMapView(jobID: jobID, importSession: importSession)
            } else {
                VStack(spacing: 8) {
                    Text(store.jobs.isEmpty ? "今天还没有工单" : "从左边选一单，或把文件拖到这里")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("把压缩包拖进来，或点「新建工单」")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .overlay {
                    if detailTargeted {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .padding(12)
                    }
                }
                .onDrop(of: [.fileURL, .folder], isTargeted: $detailTargeted) { providers in
                    acceptFiles(providers, preferredJobID: nil, preferredSlot: nil)
                }
            }
        }
    }

    private var selection: Binding<UUID?> {
        Binding(
            get: { store.selectedJobID },
            set: { newValue in
                if let newValue {
                    store.selectedJobID = newValue
                }
            }
        )
    }

    private var trimmedQuery: String {
        store.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredToday: [Job] {
        store.todayJobs.filter(jobMatches)
    }

    private var filteredIncomplete: [Job] {
        store.incompleteJobs.filter(jobMatches)
    }

    /// Jobs with preflight findings, error severity first, then warning.
    private var filteredAlerts: [Job] {
        store.jobs
            .filter { store.hasPreflightIssues($0) && jobMatches($0) }
            .sorted { lhs, rhs in
                let lErr = store.preflightFlags(for: lhs).contains(.error)
                let rErr = store.preflightFlags(for: rhs).contains(.error)
                if lErr != rErr { return lErr }
                return lhs.createdAt > rhs.createdAt
            }
    }

    private var filteredAll: [Job] {
        store.jobs.filter(jobMatches)
    }

    private var filteredCustomerGroups: [CustomerGroup] {
        customerGroups(from: store.jobs.filter(jobMatches))
    }

    /// Flat list, or grouped by customer with collapsible sections when toggled.
    @ViewBuilder
    private func jobList(_ jobs: [Job]) -> some View {
        if groupByCustomer {
            groupedJobList(customerGroups(from: jobs))
        } else {
            ForEach(jobs) { job in
                jobRow(job)
            }
            .onMove { from, to in
                handleMove(in: jobs, from: from, to: to)
            }
        }
    }

    /// Applies a SwiftUI row move to the store's manual order.
    private func handleMove(in list: [Job], from: IndexSet, to: Int) {
        guard let source = from.first, source < list.count else { return }
        var arranged = list
        let moved = arranged.remove(at: source)
        let before: UUID? = to < arranged.count ? arranged[to].id : nil
        do {
            try store.moveJob(jobID: moved.id, beforeJobID: before)
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func groupedJobList(_ groups: [CustomerGroup]) -> some View {
        ForEach(groups) { group in
            Section {
                if !isCustomerCollapsed(group.name) {
                    ForEach(group.jobs) { job in
                        jobRow(job)
                    }
                    .onMove { from, to in
                        handleMove(in: group.jobs, from: from, to: to)
                    }
                }
            } header: {
                Button {
                    toggleCustomer(group.name)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCustomerCollapsed(group.name) ? "chevron.right" : "chevron.down")
                            .frame(width: 12)
                        Text(group.name)
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 4)
                        Text("\(group.jobs.count)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func isCustomerCollapsed(_ name: String) -> Bool {
        collapsedCustomers.contains(name)
    }

    private func toggleCustomer(_ name: String) {
        if collapsedCustomers.contains(name) {
            collapsedCustomers.remove(name)
        } else {
            collapsedCustomers.insert(name)
        }
    }

    private var listIsEmpty: Bool {
        switch store.sidebarTab {
        case .today: return filteredToday.isEmpty
        case .incomplete: return filteredIncomplete.isEmpty
        case .alerts: return filteredAlerts.isEmpty
        case .all: return filteredAll.isEmpty
        case .customers: return filteredCustomerGroups.isEmpty
        }
    }

    private var emptyMessage: String? {
        if store.jobs.isEmpty { return "还没有工单。把压缩包拖进来，或点「新建工单」。" }
        if !trimmedQuery.isEmpty && listIsEmpty {
            return "没有和「\(trimmedQuery)」匹配的工单。清除搜索可看全部。"
        }
        if (quickFilter != .none || !filterCustomer.isEmpty) && listIsEmpty {
            return "当前筛选条件下没有工单，试试调整状态或客户筛选"
        }
        if store.sidebarTab == .today && filteredToday.isEmpty {
            return "今天没有要处理的工单。把压缩包拖进来，或点「新建工单」。"
        }
        if store.sidebarTab == .incomplete && filteredIncomplete.isEmpty {
            return "没有未完成的工单"
        }
        if store.sidebarTab == .alerts && filteredAlerts.isEmpty {
            return "没有检测到预检告警的工单"
        }
        if listIsEmpty { return "没有工单" }
        return nil
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { jobPendingDeletion != nil },
            set: { if !$0 { jobPendingDeletion = nil } }
        )
    }

    private var sidebarErrorPresented: Binding<Bool> {
        Binding(
            get: { sidebarError != nil },
            set: { if !$0 { sidebarError = nil } }
        )
    }

    private var finishChecklistPresented: Binding<Bool> {
        Binding(
            get: { jobPendingFinish != nil },
            set: { if !$0 { jobPendingFinish = nil } }
        )
    }

    private func customerGroups(from jobs: [Job]) -> [CustomerGroup] {
        let grouped = Dictionary(grouping: jobs) { job in
            let name = job.customer.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "未填写客户" : name
        }
        return grouped.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { name in
            CustomerGroup(
                name: name,
                jobs: (grouped[name] ?? []).sorted { $0.createdAt > $1.createdAt }
            )
        }
    }

    private func jobMatches(_ job: Job) -> Bool {
        // Quick filters (independent of the search box).
        if !filterCustomer.isEmpty, job.customer != filterCustomer { return false }
        switch quickFilter {
        case .none: break
        case .incomplete: if job.completedAt != nil { return false }
        case .completed: if job.completedAt == nil { return false }
        case .alerts: if !store.hasPreflightIssues(job) { return false }
        case .rush: if !job.isRush { return false }
        }

        let needle = trimmedQuery
        if needle.isEmpty { return true }
        let communicationText = job.communications.map(\.note).joined(separator: " ")
        let fields = [
            job.customer, job.orderNumber, job.title, job.quantity, job.material,
            job.note, job.clientNote, job.colleagueNote, communicationText,
            job.processPlan.searchText,
            store.preflightIssueText(for: job)
        ] + job.links.flatMap { [$0.title, $0.urlString, $0.note] }
          + job.assets.map(\.fileName)
        return fields.contains { field in
            field.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: .current
            ) != nil
        }
    }

    /// Jobs to show in the flat tabs, after all filters.
    private var allCustomerNames: [String] {
        Array(Set(store.jobs.map { $0.customer.isEmpty ? "未填写客户" : $0.customer }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func jobRow(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(job.title.isEmpty ? "未命名" : job.title)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if job.isRush {
                    Text("加急")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                if job.completedAt != nil {
                    Text("已完成")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            Text(factoryLine(job))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text(dueLine(job))
                    .font(.caption)
                    .foregroundStyle(job.dueBucket(on: Date()) == 0 && job.completedAt == nil ? Color.orange : Color.secondary)
                Spacer(minLength: 4)
                Text(statusLine(job))
                    .font(.caption)
                    .foregroundStyle(job.gaps.isEmpty ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            let flags = store.preflightFlags(for: job)
            if flags.contains(.error) || flags.contains(.warning) {
                Text(flags.contains(.error) ? "预检错误" : "预检提醒")
                    .font(.caption2)
                    .foregroundStyle(flags.contains(.error) ? Color.red : Color.orange)
                    .help(store.preflightIssueText(for: job))
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .tag(job.id)
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("改名…") {
                renameJob(job)
            }
            Button("在新窗口打开") {
                openWindow(id: "job", value: job.id)
            }
            Button("删除任务", role: .destructive) {
                jobPendingDeletion = job.id
            }
            if job.completedAt == nil {
                Button(job.gaps.isEmpty ? "完成任务" : "完成任务（\(job.gapSummary)）") {
                    jobPendingFinish = job.id
                }
                .disabled(!job.gaps.isEmpty)
            }
            if job.completedAt != nil {
                Button("标记未完成") {
                    setCompleted(job.id, completed: false)
                }
            }
            if job.isRush {
                Button("取消加急") { setRush(job.id, isRush: false) }
            } else {
                Button("标为加急") { setRush(job.id, isRush: true) }
            }
        }
    }

    private func factoryLine(_ job: Job) -> String {
        var parts = [job.customer, job.orderNumber].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !job.quantity.isEmpty { parts.append("数量 \(job.quantity)") }
        if !job.material.isEmpty { parts.append(job.material) }
        return parts.isEmpty ? "未填写客户" : parts.joined(separator: " · ")
    }

    private func dueLine(_ job: Job) -> String {
        if let due = job.dueDate {
            return "交期 \(Self.listDate(due))"
        }
        return "交期未填"
    }

    private func statusLine(_ job: Job) -> String {
        if job.completedAt != nil { return "已完成" }
        if job.gaps.isEmpty { return "文件已齐" }
        return job.gapSummary
    }

    /// 侧栏每一行都会用到日期。复用两个只读 formatter，避免每次重绘都新建
    /// DateFormatter（工单多或输入搜索时，这个开销会直接吃掉滚动流畅度）。
    private static let thisYearDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    private static let otherYearDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    private static func listDate(_ date: Date) -> String {
        let sameYear = Calendar.current.component(.year, from: date)
            == Calendar.current.component(.year, from: Date())
        return (sameYear ? thisYearDateFormatter : otherYearDateFormatter).string(from: date)
    }

    private func setCompleted(_ id: UUID, completed: Bool) {
        do {
            try store.setCompleted(jobID: id, completed: completed)
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    private func setRush(_ id: UUID, isRush: Bool) {
        do {
            try store.setRush(jobID: id, isRush: isRush)
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    /// Renames a job from the sidebar. Also shifts customer/order via separate fields
    /// inside JobMapView; here we change the title only, through the protected save path.
    private func renameJob(_ job: Job) {
        let alert = NSAlert()
        alert.messageText = "重命名工单"
        alert.informativeText = "输入新的工单名称，工单文件夹会同步改名。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(string: job.title)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newTitle = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty, newTitle != job.title else { return }
        var updated = job
        updated.title = newTitle
        do {
            try store.save(updated)
        } catch {
            sidebarError = error.localizedDescription
        }
    }

    private func acceptFiles(_ providers: [NSItemProvider], preferredJobID: UUID?, preferredSlot: Slot?) -> Bool {
        Task {
            let urls = await DropReader.fileURLs(from: providers)
            guard !urls.isEmpty else { return }
            _ = await importSession.stageAsync(
                urls: urls,
                preferredJobID: preferredJobID,
                preferredSlot: preferredSlot,
                store: store
            )
        }
        return true
    }
}

private struct CustomerGroup: Identifiable {
    var id: String { name }
    var name: String
    var jobs: [Job]
}

private struct NewJobSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var customer = JobDefaults.customer
    @State private var orderNumber = ""
    @State private var title = ""
    @State private var hasDueDate = false
    @State private var dueDate = Date()
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建工单")
                .font(.title2.weight(.semibold))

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
                        DatePicker("交期", selection: $dueDate, displayedComponents: .date)
                            .labelsHidden()
                    } else {
                        Text("不填写")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("取消", role: .cancel) { dismiss() }
                Spacer()
                Button("创建") { create() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { customer = store.defaultCustomer }
    }

    private func create() {
        do {
            _ = try store.createJob(
                customer: customer,
                orderNumber: orderNumber,
                title: title,
                dueDate: hasDueDate ? dueDate : nil
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
