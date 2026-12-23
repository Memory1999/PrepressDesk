import SwiftUI
import AppKit
import UniformTypeIdentifiers
/// 工艺面板：默认「快速填写」，点选即可，不必先选盒型。
/// 「按子规格分别设置」折叠保留旧的精细能力；模板与历史方案帮助一单复用。
struct ProcessPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore
    @State private var plan = ProcessPlan()
    @State private var loadedJobID: UUID?
    @State private var lastSavedPlan = ProcessPlan()
    @State private var saveTask: Task<Void, Never>?
    @State private var pendingSave = false
    @State private var errorMessage: String?
    @State private var hasSaveError = false
    @State private var copyFeedback = false
    @State private var advancedExpanded = false
    @State private var activeStyle = ""
    @State private var editingSummary = false
    @State private var summaryDrafts: [SummaryDraft] = []
    @State private var renameRequest: OptionRenameRequest?
    @State private var renameDraft = ""
    @State private var optionManagerMode: ProcessOptionManagerSheet.Mode?
    @State private var templates: [PlanTemplate] = []
    @State private var isNamingTemplate = false
    @State private var templateName = ""
    @State private var newStyle = ""
    private static let templatesKey = "prepress.processPlanTemplates"
    private var job: Job? { store.jobs.first(where: { $0.id == jobID }) }

    // MARK: - 选项与派生状态
    private var boxOptions: [String] {
        var options = ProcessPlan.boxTypes + store.customBoxes
        // 已从常用列表删除、但仍在本单里的值也要看得到、点得掉。
        if !plan.boxType.isEmpty && !options.contains(plan.boxType) { options.append(plan.boxType) }
        return options
    }
    private var paperOptions: [String] { ProcessPlan.paperOptions + store.customPapers }
    private var universalPaper: String { plan.paperItems.first(where: { $0.style == "通用" })?.paper ?? "" }
    private var styleNames: [String] { Self.perStyleNames(in: plan) }
    private var hasPerStyleData: Bool { Self.planUsesPerStyle(plan) }
    private var activeFinishingStyle: String? {
        let names = styleNames
        return names.contains(activeStyle) ? activeStyle : names.first
    }
    /// 内置分组 + 自定义分组 + 已选但已不在选项表里的值，保证任何已选值都可见可取消。
    private var groups: [FinishingGroup] {
        let names = ProcessPlan.finishingGroups.map(\.name) + store.customFinishingGroups + ["自定义"]
        var result: [FinishingGroup] = []
        for name in names {
            let options = store.finishingOptions(in: name)
            if !options.isEmpty { result.append(FinishingGroup(name: name, options: options)) }
        }
        let covered = Set(result.flatMap(\.options))
        var seen = Set<String>()
        let selected = plan.finishing
            + plan.finishingByStyle.keys.sorted().flatMap { plan.finishingByStyle[$0] ?? [] }
        let orphans = selected.filter { !covered.contains($0) && seen.insert($0).inserted }
        if !orphans.isEmpty { result.append(FinishingGroup(name: "其他已选", options: orphans)) }
        return result
    }
    private var styleChipOptions: [String] {
        var result = store.styles(for: plan.boxType)
        for style in styleNames where !result.contains(style) { result.append(style) }
        return result
    }
    private var previousJob: Job? {
        store.jobs.filter { $0.id != jobID && !$0.processPlan.isEmpty }
            .max { $0.modifiedAt < $1.modifiedAt }
    }
    private var previousSameCustomerJob: Job? {
        guard let customer = job?.customer.trimmingCharacters(in: .whitespacesAndNewlines), !customer.isEmpty
        else { return nil }
        return store.jobs
            .filter {
                $0.id != jobID && !$0.processPlan.isEmpty
                    && $0.customer.trimmingCharacters(in: .whitespacesAndNewlines) == customer
            }
            .max { $0.modifiedAt < $1.modifiedAt }
    }

    // MARK: - Body
    var body: some View {
        Group {
            if let job { content(job) }
            else {
                Text("这张工单已经不在库里").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: jobID, initial: true) { _, _ in
            if editingSummary { finishSummaryEditing() } else { flushPendingSave() }
            load()
        }
        .onDisappear {
            if editingSummary { finishSummaryEditing() } else { flushPendingSave() }
        }
        .alert("存为快速模板", isPresented: $isNamingTemplate) {
            TextField("模板名称", text: $templateName)
            Button("取消", role: .cancel) { templateName = "" }
            Button("保存模板") { saveTemplateFromPrompt() }
        } message: {
            Text("保存当前盒型、用纸、后工序与备注；同名模板会更新。")
        }
        .alert("修改名称", isPresented: renameAlertPresented) {
            TextField("新名称", text: $renameDraft)
            Button("取消", role: .cancel) {
                renameRequest = nil
                renameDraft = ""
            }
            Button("保存") { commitRename() }
        } message: {
            Text(renameRequest?.message ?? "")
        }
        .sheet(item: $optionManagerMode) { mode in
            ProcessOptionManagerSheet(
                mode: mode,
                boxType: plan.boxType,
                renameStyle: { old, new in renameStyleOption(old, to: new) },
                deleteStyle: { deleteStyleOption($0) },
                renameFinishing: { old, new, group in renameFinishingOption(old, to: new, in: group) },
                deleteFinishing: { option, group in deleteFinishingOption(option, in: group) }
            )
        }
    }
    private func content(_ job: Job) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let errorMessage { errorBanner(errorMessage) }
                quickCard.disabled(editingSummary)
                advancedSection.disabled(editingSummary)
                finishingCard.disabled(editingSummary)
                noteCard.disabled(editingSummary)
                footer.disabled(editingSummary)
                summaryCard
            }
            .padding(16)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("工艺方案").font(.title3.weight(.semibold))
                Text("按需点选，改动自动保存；盒型可以先不选。").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            saveStateLabel
            Button { optionManagerMode = .all } label: {
                Label("管理选项", systemImage: "slider.horizontal.3").font(.callout)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help("集中管理盒型、用纸、子规格和后工序选项")
            templateMenu
        }
    }
    private var saveStateLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: pendingSave ? "ellipsis.circle.fill"
                  : (hasSaveError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
            Text(pendingSave ? "输入中…" : (hasSaveError ? "尚未保存" : "已自动保存"))
        }
        .font(.caption).foregroundStyle(hasSaveError ? Color.red : Color.secondary)
        .help("点选立即保存；文字输入约 0.5 秒后自动保存。")
    }
    private var templateMenu: some View {
        Menu { templateMenuContent } label: {
            Label("模板与复用", systemImage: "bolt.fill").font(.callout)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("存为模板、套用模板，或复用最近的历史方案")
    }
    @ViewBuilder
    private var templateMenuContent: some View {
        Button { beginSaveTemplate() } label: {
            Label("将当前方案存为模板…", systemImage: "plus.rectangle.on.rectangle")
        }
        .disabled(plan.isEmpty)
        if !templates.isEmpty {
            Divider()
            Section("套用模板") {
                ForEach(templates) { template in
                    Button(template.name) { applyPlan(template.plan) }
                }
            }
            Menu {
                ForEach(templates) { template in
                    Button("删除「\(template.name)」", role: .destructive) { deleteTemplate(template) }
                }
            } label: { Label("删除模板…", systemImage: "trash") }
        }
        Divider()
        Section("历史方案（最近修改优先）") {
            Button(previousJob.map { "复用上一单方案 · \(jobLabel($0))" } ?? "复用上一单方案（暂无）") {
                if let previous = previousJob { applyPlan(previous.processPlan) }
            }
            .disabled(previousJob == nil)
            Button(previousSameCustomerJob.map { "同客户上一单 · \(jobLabel($0))" } ?? "同客户上一单（暂无）") {
                if let previous = previousSameCustomerJob { applyPlan(previous.processPlan) }
            }
            .disabled(previousSameCustomerJob == nil)
        }
    }
    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
            Text(message).font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if hasSaveError { Button("重试保存") { saveNow() }.controlSize(.small) }
            Button {
                errorMessage = nil
                hasSaveError = false
            } label: { Image(systemName: "xmark").font(.caption2) }
            .buttonStyle(.borderless).help("关闭提示")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.30), lineWidth: 0.5))
    }

    // MARK: - 卡片容器与折叠标题
    private func card<C: View>(@ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
    private func fieldRow<C: View>(label: String, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label).font(.callout.weight(.semibold)).frame(width: 34, alignment: .leading).padding(.top, 4)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func foldHeader(
        title: String, symbol: String, isExpanded: Bool, badge: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.bold)).foregroundStyle(.secondary).frame(width: 12)
                Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
                Text(title).font(.callout.weight(.medium))
                if let badge {
                    Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                }
                Spacer(minLength: 4)
                Text(isExpanded ? "收起" : "展开").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
        }
        .buttonStyle(.plain).help(isExpanded ? "收起" : "展开")
    }

    // MARK: - 快速填写：盒型 + 通用用纸
    private var quickCard: some View {
        card {
            fieldRow(label: "盒型") {
                ChipFlow(spacing: 5, lineSpacing: 5) {
                    ForEach(boxOptions, id: \.self) { box in
                        chip(box, isOn: plan.boxType == box,
                             help: plan.boxType == box ? "再次点击取消盒型" : "选择盒型「\(box)」") {
                            toggleBox(box)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().opacity(0.5)
            fieldRow(label: "用纸") {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        TextField("整单用纸，选常用纸或直接输入", text: quickPaperBinding)
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                        Menu {
                            ForEach(paperOptions, id: \.self) { paper in
                                Button { setPaperImmediately(paper, for: "通用") } label: {
                                    if paper == universalPaper { Label(paper, systemImage: "checkmark") }
                                    else { Text(paper) }
                                }
                            }
                        } label: { Label("常用纸", systemImage: "chevron.up.chevron.down").font(.callout) }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("从常用纸中单选，也可以直接在左侧输入")
                        if !universalPaper.isEmpty {
                            Button { setPaperImmediately("", for: "通用") } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless).help("清空整单用纸")
                        }
                        Spacer(minLength: 0)
                    }
                    if !styleNames.isEmpty {
                        HStack(spacing: 4) {
                            Text("本单另有 \(styleNames.count) 个子规格的单独设置。")
                                .font(.caption2).foregroundStyle(.secondary)
                            if !advancedExpanded {
                                Button("展开查看") {
                                    withAnimation(.easeInOut(duration: 0.15)) { advancedExpanded = true }
                                }
                                .buttonStyle(.borderless).font(.caption2)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 高级：按子规格分别设置
    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            foldHeader(
                title: "按子规格分别设置用纸/后工序（高级）", symbol: "square.stack.3d.up",
                isExpanded: advancedExpanded, badge: hasPerStyleData ? "已启用" : nil
            ) { withAnimation(.easeInOut(duration: 0.15)) { advancedExpanded.toggle() } }
            if advancedExpanded { card { advancedContent } }
        }
    }
    @ViewBuilder
    private var advancedContent: some View {
        Text("先选子规格，再分别选用纸；每个子规格还可以单独设置后工序。")
            .font(.caption).foregroundStyle(.secondary)
        HStack(spacing: 6) {
            Text("子规格按钮").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button { optionManagerMode = .styles(plan.boxType) } label: {
                Label("修改/删除子规格", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.borderless).font(.caption2)
            .disabled(plan.boxType.isEmpty)
            .help("改名或删除子规格按钮；也可以右键任意子规格按钮操作")
        }
        if styleChipOptions.isEmpty {
            Text(plan.boxType.isEmpty ? "选盒型后会列出常用子规格；也可以直接输入新增。" : "可直接输入新增子规格。")
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            ChipFlow(spacing: 5, lineSpacing: 5) {
                ForEach(styleChipOptions, id: \.self) { style in
                    chip(style, isOn: styleNames.contains(style), help: "点选/取消子规格「\(style)」；右键可改名或删除") {
                        toggleStyle(style)
                    }
                    .contextMenu {
                        Button { beginRenameStyle(style) } label: {
                            Label("修改名称…", systemImage: "pencil")
                        }
                        Button(role: .destructive) { deleteStyleOption(style) } label: {
                            Label("删除此子规格按钮", systemImage: "trash")
                        }
                    }
                }
            }
        }
        HStack(spacing: 6) {
            TextField("新增子规格，例如 小盒", text: $newStyle)
                .textFieldStyle(.roundedBorder).onSubmit { addCustomStyle() }
            Button("添加子规格") { addCustomStyle() }.disabled(trimmed(newStyle).isEmpty)
        }
        if styleNames.isEmpty {
            Text("还没有子规格。未设置时，使用上面的整单用纸与通用后工序。")
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            Divider()
            Text("各子规格用纸").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(styleNames, id: \.self) { style in stylePaperRow(style) }
            }
            Divider()
            Text("子规格专用后工序").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ChipFlow(spacing: 5, lineSpacing: 5) {
                ForEach(styleNames, id: \.self) { style in
                    chip(style, isOn: activeFinishingStyle == style) { activeStyle = style }
                }
            }
            if let style = activeFinishingStyle { styleFinishingEditor(style) }
        }
    }
    private func stylePaperRow(_ style: String) -> some View {
        HStack(spacing: 5) {
            Text(style).font(.callout.weight(.medium)).lineLimit(1)
                .frame(width: 62, alignment: .leading).help(style)
            TextField("选常用纸或输入", text: paperBinding(for: style)).textFieldStyle(.roundedBorder)
            Menu {
                ForEach(paperOptions, id: \.self) { paper in
                    Button(paper) { setPaperImmediately(paper, for: style) }
                }
            } label: { Image(systemName: "chevron.up.chevron.down").frame(width: 18, height: 18) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("从常用纸中单选")
            Button { toggleStyle(style) } label: {
                Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless).help("移除子规格「\(style)」及其专用设置")
        }
    }
    /// 每个子规格单独选中的后工序；未设置（未选中任何项）时沿用通用后工序。
    private func styleFinishingEditor(_ style: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("只对「\(style)」生效；全不选则沿用通用后工序。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { optionManagerMode = .finishing } label: {
                    Label("修改/删除后工序按钮", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderless).font(.caption2)
                .help("改名或删除后工序按钮；也可以右键任意按钮操作")
            }
            finishingGroupsView(selected: plan.finishingByStyle[style] ?? []) {
                toggleStyleFinishing($0, for: style)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }

    // MARK: - 后工序 chips（通用与子规格共用同一套分组）
    private var finishingCard: some View {
        card {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(hasPerStyleData ? "通用后工序" : "后工序", systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
                Text("可多选，点一下切换").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if hasPerStyleData && !plan.finishing.isEmpty {
                    Text("通用已选 \(plan.finishing.count) 项").font(.caption).foregroundStyle(.secondary)
                }
                Button { optionManagerMode = .finishing } label: {
                    Label("修改/删除按钮", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderless).font(.caption2)
                .help("改名或删除后工序按钮；也可以右键任意按钮操作")
            }
            if groups.isEmpty {
                Text("暂无可选后工序，可在下方的「管理选项」里添加。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                finishingGroupsView(selected: plan.finishing) { toggleFinishing($0) }
            }
        }
    }
    @ViewBuilder
    private func finishingGroupsView(selected: [String], toggle: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(groups) { group in
                HStack(alignment: .top, spacing: 8) {
                    Text(group.name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 76, alignment: .leading).padding(.top, 5).lineLimit(2).help(group.name)
                    ChipFlow(spacing: 5, lineSpacing: 5) {
                        ForEach(group.options, id: \.self) { option in
                            if group.name == "其他已选" {
                                chip(option, isOn: selected.contains(option), help: finishingName(option)) {
                                    toggle(option)
                                }
                            } else {
                                chip(option, isOn: selected.contains(option),
                                     help: "\(finishingName(option))；右键可改名或删除") {
                                    toggle(option)
                                }
                                .contextMenu {
                                    Button { beginRenameFinishing(option, group: group.name) } label: {
                                        Label("修改名称…", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        deleteFinishingOption(option, in: group.name)
                                    } label: {
                                        Label("删除此后工序按钮", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
    private func chip(
        _ label: String, isOn: Bool, tint: Color = .accentColor, help: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isOn { Image(systemName: "checkmark").font(.caption2.weight(.bold)) }
                Text(label).font(.callout).lineLimit(1)
            }
            .foregroundStyle(isOn ? tint : Color.primary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isOn ? tint.opacity(0.14) : Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isOn ? tint.opacity(0.42) : Color.primary.opacity(0.08), lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help ?? label)
    }
    /// 汇总名带分组，例如「覆膜·哑膜」，避免不同分组同名时看不懂。
    private func finishingName(_ option: String) -> String {
        for group in groups where group.name != "其他已选" && group.options.contains(option) {
            return "\(group.name)·\(option)"
        }
        return ProcessPlan.displayName(for: option)
    }

    // MARK: - 备注、底栏、总结输出
    private var noteCard: some View {
        card {
            fieldRow(label: "备注") {
                TextField("选填，例如：客户要求先打样", text: noteBinding, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(2...5).padding(8)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
    }
    private var footer: some View {
        HStack(spacing: 10) {
            Toggle("不需要做工艺", isOn: Binding(
                get: { self.job?.waiveProcess ?? false }, set: { setWaive($0) }
            ))
            .toggleStyle(.checkbox)
            .help("勾选后，完成清单不再要求本单有工艺方案或工艺文件。")
            Spacer(minLength: 8)
            if !plan.isEmpty {
                Button("清空工艺方案", role: .destructive) { clearPlan() }
                    .buttonStyle(.borderless).font(.caption)
                    .help("清空盒型、用纸、后工序和备注（保留『不需要做工艺』的设置）")
            }
        }
    }
    private var summaryCard: some View {
        card {
            HStack(spacing: 8) {
                Label("工艺总结", systemImage: "doc.text").font(.callout.weight(.semibold))
                Text("已填 \(plan.filledCount) 项").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if editingSummary {
                    Button("取消") { cancelSummaryEditing() }
                        .controlSize(.small)
                    Button("完成") { finishSummaryEditing() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { beginSummaryEditing() } label: {
                        Label("修改后工序", systemImage: "pencil")
                    }
                    .controlSize(.small)
                    .help("直接修改总结里的后工序文字，例如把「局部UV」改成「丝印UV」")
                    Button { copySummary() } label: {
                        Label(copyFeedback ? "已复制" : "复制文字",
                              systemImage: copyFeedback ? "checkmark.circle.fill" : "doc.on.doc")
                    }
                    .controlSize(.small)
                    Button { exportSummary() } label: {
                        Label("保存 TXT", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)
                }
            }
            if editingSummary {
                VStack(alignment: .leading, spacing: 8) {
                    Text("可直接修改每行的用纸和后工序文字；例如把「局部UV」改成「丝印UV」。改完点「完成」。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(summaryDrafts) { draft in
                        summaryEditRow(draft.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.5))
            } else if plan.summaryLines.allSatisfy({ $0.tokens.isEmpty }) {
                Text("还没有选择盒型、用纸或后工序。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.summaryLines) { line in
                        Text(line.text)
                            .font(.callout.weight(.medium))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("格式：子规格+用纸+后工序；点右上角「修改后工序」可直接改文字。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
    }
    @ViewBuilder
    private func summaryEditRow(_ draftID: String) -> some View {
        if let draft = summaryDrafts.first(where: { $0.id == draftID }) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if !draft.heading.isEmpty {
                        Text(draft.heading).font(.callout.weight(.semibold)).lineLimit(1)
                        Text("+").foregroundStyle(.secondary)
                    }
                    TextField("用纸", text: summaryPaperBinding(draftID))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 118)
                    ForEach(Array(draft.finishing.enumerated()), id: \.offset) { pair in
                        Text("+").foregroundStyle(.secondary)
                        HStack(spacing: 2) {
                            TextField("后工序", text: summaryFinishingBinding(draftID, index: pair.offset))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 92)
                            Button { removeSummaryFinishing(draftID, at: pair.offset) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("移除「\(pair.element)」")
                        }
                    }
                    Button { appendSummaryFinishing(draftID) } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .help("给这一行添加一条后工序")
                }
            }
        }
    }
    private var summaryText: String {
        var lines: [String] = ["工艺总结", "────────────────"]
        let summary = plan.summaryLines.map(\.text).filter { !$0.isEmpty }
        if summary.isEmpty { lines.append("（未填写）") } else { lines.append(contentsOf: summary) }
        let trimmedNote = plan.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty { lines.append("备注：\(trimmedNote)") }
        if job?.waiveProcess == true { lines.append("说明：本工单已标记为不需要做工艺") }
        return lines.joined(separator: "\n")
    }
    // MARK: - 工艺总结直接修改
    private func beginSummaryEditing() {
        summaryDrafts = plan.summaryLines.map { line in
            let hadOwnPaper = plan.paperItems.contains {
                $0.style == line.style && !line.style.isEmpty && !$0.paper.isEmpty
            }
            return SummaryDraft(
                id: line.id, heading: line.heading, style: line.style,
                hadOwnPaper: hadOwnPaper, initialPaper: line.paper,
                paper: line.paper, finishing: line.finishing,
                originalFinishing: line.finishing
            )
        }
        editingSummary = true
    }
    private func cancelSummaryEditing() {
        editingSummary = false
        summaryDrafts = []
    }
    private func finishSummaryEditing() {
        applySummaryDrafts()
        editingSummary = false
        summaryDrafts = []
        saveNow()
    }
    private func applySummaryDrafts() {
        var updated = plan
        for draft in summaryDrafts {
            let paper = trimmed(draft.paper)
            let cleaned = draft.finishing
                .map(trimmed)
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { result, token in
                    if !result.contains(token) { result.append(token) }
                }
            if draft.style.isEmpty {
                if let index = updated.paperItems.firstIndex(where: { $0.style == "通用" }) {
                    if paper.isEmpty { updated.paperItems.remove(at: index) }
                    else if updated.paperItems[index].paper != paper { updated.paperItems[index].paper = paper }
                } else if !paper.isEmpty {
                    updated.paperItems.insert(PaperItem(style: "通用", paper: paper), at: 0)
                }
                if cleaned != draft.originalFinishing { updated.finishing = cleaned }
            } else {
                if draft.hadOwnPaper || paper != draft.initialPaper {
                    if let index = updated.paperItems.firstIndex(where: { $0.style == draft.style }) {
                        if updated.paperItems[index].paper != paper { updated.paperItems[index].paper = paper }
                    } else if !paper.isEmpty {
                        updated.paperItems.append(PaperItem(style: draft.style, paper: paper))
                    }
                }
                if cleaned != draft.originalFinishing {
                    // 清空表示该子规格明确「不做后工序」，不再沿用通用后工序。
                    updated.finishingByStyle[draft.style] = cleaned
                }
            }
        }
        plan = updated
    }
    private func summaryPaperBinding(_ id: String) -> Binding<String> {
        Binding(
            get: { summaryDrafts.first(where: { $0.id == id })?.paper ?? "" },
            set: { value in
                guard let index = summaryDrafts.firstIndex(where: { $0.id == id }) else { return }
                summaryDrafts[index].paper = value
            }
        )
    }
    private func summaryFinishingBinding(_ id: String, index: Int) -> Binding<String> {
        Binding(
            get: {
                guard let draft = summaryDrafts.first(where: { $0.id == id }),
                      draft.finishing.indices.contains(index) else { return "" }
                return draft.finishing[index]
            },
            set: { value in
                guard let draftIndex = summaryDrafts.firstIndex(where: { $0.id == id }),
                      summaryDrafts[draftIndex].finishing.indices.contains(index) else { return }
                summaryDrafts[draftIndex].finishing[index] = value
            }
        )
    }
    private func removeSummaryFinishing(_ id: String, at index: Int) {
        guard let draftIndex = summaryDrafts.firstIndex(where: { $0.id == id }),
              summaryDrafts[draftIndex].finishing.indices.contains(index) else { return }
        summaryDrafts[draftIndex].finishing.remove(at: index)
    }
    private func appendSummaryFinishing(_ id: String) {
        guard let draftIndex = summaryDrafts.firstIndex(where: { $0.id == id }) else { return }
        summaryDrafts[draftIndex].finishing.append("")
    }
    private func copySummary() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(summaryText, forType: .string)
        copyFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copyFeedback = false }
    }
    private func exportSummary() {
        let panel = NSSavePanel()
        panel.title = "保存工艺总结"
        panel.nameFieldStringValue = "工艺总结.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try summaryText.write(to: url, atomically: true, encoding: .utf8) }
        catch { errorMessage = "保存 TXT 失败：\(error.localizedDescription)" }
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 数据绑定（文字输入走 0.5 秒防抖，点选立即保存）
    private var quickPaperBinding: Binding<String> {
        Binding(get: { universalPaper }, set: { newValue in
            if let index = plan.paperItems.firstIndex(where: { $0.style == "通用" }) {
                guard plan.paperItems[index].paper != newValue else { return }
                if newValue.isEmpty { plan.paperItems.remove(at: index) }
                else { plan.paperItems[index].paper = newValue }
            } else if !newValue.isEmpty {
                plan.paperItems.insert(PaperItem(style: "通用", paper: newValue), at: 0)
            } else { return }
            scheduleSave()
        })
    }
    private var noteBinding: Binding<String> {
        Binding(get: { plan.note }, set: { newValue in
            guard plan.note != newValue else { return }
            plan.note = newValue
            scheduleSave()
        })
    }
    private func paperBinding(for style: String) -> Binding<String> {
        Binding(
            get: { plan.paperItems.first(where: { $0.style == style })?.paper ?? "" },
            set: { newValue in
                if let index = plan.paperItems.firstIndex(where: { $0.style == style }) {
                    guard plan.paperItems[index].paper != newValue else { return }
                    plan.paperItems[index].paper = newValue
                } else if !newValue.isEmpty {
                    plan.paperItems.append(PaperItem(style: style, paper: newValue))
                } else { return }
                scheduleSave()
            }
        )
    }
    private func scheduleSave() {
        saveTask?.cancel()
        pendingSave = true
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            saveTask = nil
            pendingSave = false
            persistNow()
        }
    }
    private func cancelPendingSave() {
        saveTask?.cancel()
        saveTask = nil
        pendingSave = false
    }
    private func saveNow() {
        cancelPendingSave()
        persistNow()
    }
    /// 离开当前工单或视图时，把尚未到防抖时间的修改立即写盘。
    private func flushPendingSave() {
        guard loadedJobID != nil else { return }
        if plan != lastSavedPlan { saveNow() } else { cancelPendingSave() }
    }
    private func persistNow() {
        guard let target = loadedJobID else { return }
        guard plan != lastSavedPlan else { return }
        guard var fresh = store.jobs.first(where: { $0.id == target }) else {
            errorMessage = "这张工单已经不在库里，未保存。"
            hasSaveError = true
            return
        }
        fresh.processPlan = plan
        do {
            try store.save(fresh)
            lastSavedPlan = plan
            hasSaveError = false
            errorMessage = nil
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
            hasSaveError = true
        }
    }
    private func setWaive(_ value: Bool) {
        guard loadedJobID != nil,
              var fresh = store.jobs.first(where: { $0.id == (loadedJobID ?? jobID) }),
              fresh.waiveProcess != value else { return }
        fresh.waiveProcess = value
        fresh.processPlan = plan
        cancelPendingSave()
        do {
            try store.save(fresh)
            lastSavedPlan = plan
            hasSaveError = false
            errorMessage = nil
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
            hasSaveError = true
        }
    }

    // MARK: - 点选与维护操作
    private func toggleBox(_ box: String) {
        plan.boxType = (plan.boxType == box) ? "" : box
        saveNow()
    }
    private func toggleFinishing(_ option: String) {
        if let index = plan.finishing.firstIndex(of: option) { plan.finishing.remove(at: index) }
        else { plan.finishing.append(option) }
        saveNow()
    }
    private func toggleStyle(_ style: String) {
        if styleNames.contains(style) {
            plan.paperItems.removeAll { $0.style == style }
            plan.finishingByStyle.removeValue(forKey: style)
            if activeStyle == style { activeStyle = Self.perStyleNames(in: plan).first ?? "" }
        } else {
            plan.paperItems.append(PaperItem(style: style))
            activeStyle = style
        }
        saveNow()
    }
    private func toggleStyleFinishing(_ option: String, for style: String) {
        var list = plan.finishingByStyle[style] ?? []
        if let index = list.firstIndex(of: option) { list.remove(at: index) } else { list.append(option) }
        if list.isEmpty { plan.finishingByStyle.removeValue(forKey: style) }
        else { plan.finishingByStyle[style] = list }
        saveNow()
    }
    private func setPaperImmediately(_ paper: String, for style: String) {
        if let index = plan.paperItems.firstIndex(where: { $0.style == style }) {
            if paper.isEmpty && style == "通用" { plan.paperItems.remove(at: index) }
            else if plan.paperItems[index].paper != paper { plan.paperItems[index].paper = paper }
        } else if !paper.isEmpty {
            let item = PaperItem(style: style, paper: paper)
            if style == "通用" { plan.paperItems.insert(item, at: 0) } else { plan.paperItems.append(item) }
        }
        saveNow()
    }
    private func clearPlan() {
        plan = ProcessPlan()
        editingSummary = false
        summaryDrafts = []
        advancedExpanded = false
        activeStyle = ""
        saveNow()
    }
    private func addCustomStyle() {
        let value = trimmed(newStyle)
        guard !value.isEmpty else { return }
        if !plan.boxType.isEmpty { store.addCustomStyle(value, for: plan.boxType) }
        if !styleNames.contains(value) { plan.paperItems.append(PaperItem(style: value)) }
        activeStyle = value
        newStyle = ""
        saveNow()
    }

    // MARK: - 子规格 / 后工序按钮改名与删除
    private var renameAlertPresented: Binding<Bool> {
        Binding(
            get: { renameRequest != nil },
            set: { show in
                if !show {
                    renameRequest = nil
                    renameDraft = ""
                }
            }
        )
    }
    private func beginRenameStyle(_ style: String) {
        renameDraft = style
        renameRequest = OptionRenameRequest(kind: .style, old: style)
    }
    private func beginRenameFinishing(_ option: String, group: String) {
        renameDraft = option
        renameRequest = OptionRenameRequest(kind: .finishing(group), old: option)
    }
    private func commitRename() {
        guard let request = renameRequest else { return }
        let newName = trimmed(renameDraft)
        renameRequest = nil
        renameDraft = ""
        guard !newName.isEmpty, newName != request.old else { return }
        switch request.kind {
        case .style:
            _ = renameStyleOption(request.old, to: newName)
        case .finishing(let group):
            _ = renameFinishingOption(request.old, to: newName, in: group)
        }
    }
    @discardableResult
    private func renameStyleOption(_ old: String, to newName: String) -> Bool {
        guard let renamed = store.renameStyle(old, to: newName, for: plan.boxType) else {
            errorMessage = "改名失败：「\(newName)」为空或与已有子规格重复。"
            return false
        }
        var updated = plan
        for index in updated.paperItems.indices where updated.paperItems[index].style == old {
            updated.paperItems[index].style = renamed
        }
        if let list = updated.finishingByStyle.removeValue(forKey: old) {
            updated.finishingByStyle[renamed] = list
        }
        plan = updated
        if activeStyle == old { activeStyle = renamed }
        errorMessage = nil
        if plan != lastSavedPlan { saveNow() }
        return true
    }
    private func deleteStyleOption(_ style: String) {
        store.removeStyleOption(style, for: plan.boxType)
        let wasSelected = plan.paperItems.contains { $0.style == style } || plan.finishingByStyle[style] != nil
        if wasSelected {
            plan.paperItems.removeAll { $0.style == style }
            plan.finishingByStyle.removeValue(forKey: style)
            if activeStyle == style { activeStyle = "" }
            saveNow()
        }
    }
    @discardableResult
    private func renameFinishingOption(_ old: String, to newName: String, in group: String) -> Bool {
        guard let renamed = store.renameFinishingOption(old, to: newName, in: group) else {
            errorMessage = "改名失败：「\(newName)」为空或与已有后工序重复。"
            return false
        }
        var updated = plan
        replaceFinishingToken(old, with: renamed, in: &updated.finishing)
        for style in Array(updated.finishingByStyle.keys) {
            var list = updated.finishingByStyle[style] ?? []
            replaceFinishingToken(old, with: renamed, in: &list)
            updated.finishingByStyle[style] = list
        }
        plan = updated
        errorMessage = nil
        if plan != lastSavedPlan { saveNow() }
        return true
    }
    private func deleteFinishingOption(_ option: String, in group: String) {
        store.removeFinishingOption(option, in: group)
        let allGroups = ProcessPlan.finishingGroups.map(\.name) + store.customFinishingGroups + ["自定义"]
        let stillVisible = allGroups.contains { store.finishingOptions(in: $0).contains(option) }
        guard !stillVisible else { return }
        var updated = plan
        updated.finishing.removeAll { $0 == option }
        for style in Array(updated.finishingByStyle.keys) {
            var list = updated.finishingByStyle[style] ?? []
            list.removeAll { $0 == option }
            updated.finishingByStyle[style] = list
        }
        plan = updated
        if plan != lastSavedPlan { saveNow() }
    }
    private func replaceFinishingToken(_ old: String, with newName: String, in list: inout [String]) {
        var result: [String] = []
        for token in list {
            let value = token == old ? newName : token
            if !value.isEmpty && !result.contains(value) { result.append(value) }
        }
        list = result
    }

    // MARK: - 模板与历史方案
    private func beginSaveTemplate() {
        guard !plan.isEmpty else { return }
        templateName = suggestedTemplateName()
        isNamingTemplate = true
    }
    private func suggestedTemplateName() -> String {
        var parts: [String] = []
        if !plan.boxType.isEmpty { parts.append(plan.boxType) }
        let papers = plan.paperItems.map(\.paper).filter { !$0.isEmpty }
        if let first = papers.first { parts.append(papers.count > 1 ? "\(first) 等" : first) }
        if let first = plan.finishing.first { parts.append(plan.finishing.count > 1 ? "\(first) 等" : first) }
        if parts.isEmpty { parts.append("工艺模板 \(templates.count + 1)") }
        return parts.joined(separator: " · ")
    }
    private func saveTemplateFromPrompt() {
        let raw = trimmed(templateName)
        let name = raw.isEmpty ? suggestedTemplateName() : raw
        let existing = templates.firstIndex(where: { $0.name == name })
        let template = PlanTemplate(
            id: existing.map { templates[$0].id } ?? UUID(), name: name, plan: plan, savedAt: Date()
        )
        if let existing { templates[existing] = template } else { templates.insert(template, at: 0) }
        persistTemplates()
        templateName = ""
    }
    private func deleteTemplate(_ template: PlanTemplate) {
        templates.removeAll { $0.id == template.id }
        persistTemplates()
    }
    private func applyPlan(_ incoming: ProcessPlan) {
        var next = incoming
        next.migrateLegacy()
        editingSummary = false
        summaryDrafts = []
        cancelPendingSave()
        plan = next
        advancedExpanded = Self.planUsesPerStyle(next)
        activeStyle = Self.perStyleNames(in: next).first ?? ""
        saveNow()
    }
    private func loadTemplates() {
        guard let data = UserDefaults.standard.data(forKey: Self.templatesKey),
              let decoded = try? JSONDecoder().decode([PlanTemplate].self, from: data)
        else {
            templates = []
            return
        }
        templates = decoded
    }
    private func persistTemplates() {
        do { UserDefaults.standard.set(try JSONEncoder().encode(templates), forKey: Self.templatesKey) }
        catch { errorMessage = "模板保存失败：\(error.localizedDescription)" }
    }
    private func jobLabel(_ job: Job) -> String {
        [job.customer, job.title].map(trimmed).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: - 装载与刷新
    private func load() {
        cancelPendingSave()
        guard let job else {
            loadedJobID = nil
            plan = ProcessPlan()
            lastSavedPlan = ProcessPlan()
            errorMessage = nil
            hasSaveError = false
            return
        }
        var loaded = job.processPlan
        loaded.migrateLegacy()
        plan = loaded
        lastSavedPlan = loaded
        loadedJobID = job.id
        errorMessage = nil
        hasSaveError = false
        advancedExpanded = Self.planUsesPerStyle(loaded)
        activeStyle = Self.perStyleNames(in: loaded).first ?? ""
        newStyle = ""
        isNamingTemplate = false
        templateName = ""
        loadTemplates()
    }
    private static func perStyleNames(in plan: ProcessPlan) -> [String] {
        var names: [String] = []
        for item in plan.paperItems where !item.style.isEmpty && item.style != "通用" {
            if !names.contains(item.style) { names.append(item.style) }
        }
        for key in plan.finishingByStyle.keys.sorted() where !key.isEmpty && key != "通用" {
            if !names.contains(key) { names.append(key) }
        }
        return names
    }
    private static func planUsesPerStyle(_ plan: ProcessPlan) -> Bool {
        !plan.finishingByStyle.isEmpty
            || plan.paperItems.contains { !$0.style.isEmpty && $0.style != "通用" }
    }
}

// MARK: - 本文件私有类型
private struct OptionRenameRequest: Identifiable {
    enum Kind {
        case style
        case finishing(String)
    }
    let id = UUID()
    let kind: Kind
    let old: String

    var message: String {
        switch kind {
        case .style:
            return "修改子规格「\(old)」的名称，本单已选用纸会一起改名。"
        case .finishing(let group):
            return "修改「\(group)」里后工序「\(old)」的名称，本单已选内容会一起改名。"
        }
    }
}
private struct SummaryDraft: Identifiable {
    let id: String
    let heading: String
    let style: String
    let hadOwnPaper: Bool
    let initialPaper: String
    var paper: String
    var finishing: [String]
    let originalFinishing: [String]
}
private struct PlanTemplate: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var plan: ProcessPlan
    var savedAt: Date
}
/// 自动折行的紧凑 chip 流：不把每个 chip 拉成等宽格子。
private struct ChipFlow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 5
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widestLine: CGFloat = 0
        var measuredAny = false
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                widestLine = max(widestLine, x - spacing)
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            measuredAny = true
        }
        if measuredAny { widestLine = max(widestLine, x - spacing) }
        return CGSize(width: proposal.width ?? widestLine, height: measuredAny ? y + lineHeight : 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > bounds.width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
