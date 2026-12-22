import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 工艺面板：① 选盒型 → ② 选用纸 → ③ 选后工序（按类别分组）+ 备注。
/// 已选与自定义选项统一在一个「当前方案」区管理。改动即时保存到 job.json。
struct ProcessPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore

    @State private var plan = ProcessPlan()
    @State private var newFinishing = ""
    @State private var newFinishingGroup = ""
    @State private var newPaper = ""
    @State private var newBox = ""
    @State private var newStyle = ""
    @State private var newGroupOptions: [String: String] = [:]
    @State private var expandedGroups: Set<String> = []
    @State private var actionError: String?
    @State private var copyFeedback = false

    private let chipColumns = [GridItem(.adaptive(minimum: 140), spacing: 8)]
    private let summaryColumns = [GridItem(.adaptive(minimum: 190), spacing: 8)]

    private var job: Job? { store.jobs.first(where: { $0.id == jobID }) }

    private var boxOptions: [String] {
        ProcessPlan.boxTypes + store.customBoxes
    }

    private var paperOptions: [String] {
        ProcessPlan.paperOptions + store.customPapers
    }

    /// 当前盒型可选的子规格（内置 + 自定义）。
    private var availableStyles: [String] {
        store.styles(for: plan.boxType)
    }

    @ViewBuilder
    private func paperItemRow(_ item: PaperItem) -> some View {
        HStack(spacing: 6) {
            Text(item.style)
                .font(.caption.weight(.semibold))
                .frame(width: 52, alignment: .leading)
            TextField("选或输入用纸", text: bindingForPaper(item.style))
                .textFieldStyle(.roundedBorder)
                .onChange(of: plan.paperItems.first { $0.style == item.style }?.paper ?? "") { _, _ in commit() }
            Menu {
                ForEach(paperOptions, id: \.self) { paper in
                    Button(paper) { setPaper(paper, for: item.style) }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down").frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Button {
                plan.paperItems.removeAll { $0.style == item.style }
                commit()
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("移除子规格 \(item.style)")
        }
    }

    private func bindingForPaper(_ style: String) -> Binding<String> {
        guard let index = plan.paperItems.firstIndex(where: { $0.style == style }) else {
            return .constant("")
        }
        return Binding(
            get: { plan.paperItems[index].paper },
            set: { plan.paperItems[index].paper = $0 }
        )
    }

    private func setPaper(_ paper: String, for style: String) {
        guard let index = plan.paperItems.firstIndex(where: { $0.style == style }) else { return }
        plan.paperItems[index].paper = paper
        commit()
    }

    /// 实际展示的分组：内置项（排除已隐藏）+ 用户自建分组 + 各组自定义项。
    private var groups: [FinishingGroup] {
        var result = ProcessPlan.finishingGroups.compactMap { group -> FinishingGroup? in
            let options = store.finishingOptions(in: group.name)
            return options.isEmpty ? nil : FinishingGroup(name: group.name, options: options)
        }
        // Custom groups stay visible even when empty, so options can be added into them.
        result += store.customFinishingGroups.map {
            FinishingGroup(name: $0, options: store.finishingOptions(in: $0))
        }
        let flat = store.finishingOptions(in: "自定义")
        if !flat.isEmpty {
            result.append(FinishingGroup(name: "自定义", options: flat))
        }
        return result
    }

    /// 已选子规格（工序按这些规格逐个挂接）。没有子规格时用「通用」兜底。
    private var finishingStyles: [String] {
        let styles = plan.paperItems.map(\.style)
        return styles.isEmpty ? ["通用"] : styles
    }

    /// 一个工序应用在哪些目标：通用(plan.finishing) + 各子规格(finishingByStyle)。
    private func finishingTargets(for option: String) -> Set<String> {
        var result = Set<String>()
        if plan.finishing.contains(option) { result.insert("通用") }
        for (style, options) in plan.finishingByStyle where options.contains(option) {
            result.insert(style)
        }
        return result
    }

    private func isFinishing(_ option: String, appliedTo target: String) -> Bool {
        finishingTargets(for: option).contains(target)
    }

    /// 点击工序行里的某个规格标签：就地切换该工序在这个规格上的应用。
    private func toggleFinishing(_ option: String, for target: String) {
        if target == "通用" {
            if let index = plan.finishing.firstIndex(of: option) {
                plan.finishing.remove(at: index)
            } else {
                plan.finishing.append(option)
            }
        } else {
            var list = plan.finishingByStyle[target] ?? []
            if let index = list.firstIndex(of: option) {
                list.remove(at: index)
            } else {
                list.append(option)
            }
            if list.isEmpty { plan.finishingByStyle.removeValue(forKey: target) }
            else { plan.finishingByStyle[target] = list }
        }
        commit()
    }

    /// 选项展示名带上其所属分组，自定义到「覆膜」下的「彩虹膜」也会显示为「覆膜·彩虹膜」。
    private func finishingName(_ option: String) -> String {
        for group in groups where group.options.contains(option) {
            return "\(group.name)·\(option)"
        }
        return ProcessPlan.displayName(for: option)
    }

    var body: some View {
        Group {
            if let job {
                content(job)
            } else {
                Text("这张工单已经不在库里")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: jobID, initial: true) { _, _ in load() }
    }

    private func content(_ job: Job) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                header
                if let actionError {
                    Text(actionError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                stepCard(
                    number: "1", title: "盒型",
                    subtitle: "先选盒型，再选子规格和用纸"
                ) {
                    LazyVGrid(columns: chipColumns, alignment: .leading, spacing: 8) {
                        ForEach(boxOptions, id: \.self) { box in
                            choiceChip(box, isOn: plan.boxType == box, tint: .blue) {
                                plan.boxType = (plan.boxType == box) ? "" : box
                                commit()
                            }
                        }
                    }
                    addRow(placeholder: "新增盒型，例如 飞机盒", text: $newBox, button: "新增") {
                        addCustomBox()
                    }
                }

                stepCard(
                    number: "2", title: "子规格 → 用纸",
                    subtitle: plan.boxType.isEmpty
                        ? "请先选盒型（第 1 步）"
                        : "「\(plan.boxType)」下可有小盒/中盒等，每个规格单独选用纸"
                ) {
                    if plan.boxType.isEmpty {
                        Text("未选盒型时不可选规格和用纸，避免盒型与材质对不上。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else {
                        // 子规格选择区（点击添加/删除一行）
                        VStack(alignment: .leading, spacing: 6) {
                            Text("子规格（点击选用，可多选）：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: chipColumns, alignment: .leading, spacing: 8) {
                                ForEach(availableStyles, id: \.self) { style in
                                    choiceChip(
                                        style,
                                        isOn: plan.paperItems.contains { $0.style == style },
                                        tint: .blue
                                    ) {
                                        toggleStyle(style)
                                    }
                                }
                            }
                            addRow(placeholder: "新增子规格，例如 小盒", text: $newStyle, button: "新增") {
                                addCustomStyle()
                            }
                        }

                        Divider()

                        // 每个子规格一行，独立选用纸
                        if plan.paperItems.isEmpty {
                            Text("先点上面的子规格，再为它选用纸。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(plan.paperItems) { item in
                                    paperItemRow(item)
                                }
                            }
                        }
                        addRow(placeholder: "新增用纸，例如 350G镭射银", text: $newPaper, button: "新增用纸") {
                            addCustomPaper()
                        }
                    }
                }

                stepCard(
                    number: "3", title: "印刷后工序",
                    subtitle: "每个工序直接点选它要应用的规格，小盒/中盒可各不相同"
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(groups) { group in
                            groupSection(group)
                        }
                    }
                    addRow(placeholder: "自定义后工序，回车添加", text: $newFinishing, button: "添加") {
                        addCustomFinishing()
                    }
                    addRow(placeholder: "新建后工序分组，例如 表面处理", text: $newFinishingGroup, button: "新建分组") {
                        addFinishingGroup()
                    }
                    if !store.hiddenFinishingOptions.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已移除的选项（点 + 恢复）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: chipColumns, alignment: .leading, spacing: 6) {
                                ForEach(store.hiddenFinishingOptions, id: \.self) { option in
                                    Button {
                                        store.unhideFinishingOption(option)
                                    } label: {
                                        Label(option, systemImage: "plus.circle")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("恢复 \(option)")
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }

                unifiedSelectionCard

                GroupBox("工艺备注") {
                    TextEditor(text: $plan.note)
                        .font(.body)
                        .frame(minHeight: 52)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        }
                        .onChange(of: plan.note) { _, _ in commit() }
                }

                HStack {
                    Toggle("不需要做工艺", isOn: Binding(
                        get: { job.waiveProcess },
                        set: { newValue in
                            var updated = job
                            updated.waiveProcess = newValue
                            do { try store.save(updated) } catch { actionError = error.localizedDescription }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    Spacer()
                    if !plan.isEmpty {
                        Button("清空工艺方案", role: .destructive) {
                            plan = ProcessPlan()
                            commit()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                Spacer(minLength: 0)
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            summaryCard
                .frame(width: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
    }

    // MARK: - 步骤卡片

    @ViewBuilder
    private func stepCard<C: View>(
        number: String, title: String, subtitle: String,
        @ViewBuilder content: () -> C
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(number)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color(nsColor: .controlAccentColor)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.headline)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                content()
            }
            .padding(4)
        }
    }

    private func addRow(
        placeholder: String, text: Binding<String>, button: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(action)
            Button(button, action: action)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: - 后工序分组

    @ViewBuilder
    private func groupSection(_ group: FinishingGroup) -> some View {
        let selectedCount = group.options.filter { plan.finishing.contains($0) }.count
        let expanded = expandedGroups.contains(group.name)
        VStack(alignment: .leading, spacing: 0) {
            // 整行（包括蓝色圆形图标）都是一个按钮，避免只点系统默认小箭头才有效。
            Button {
                toggleGroup(group.name)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down.circle.fill" : "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                    Text(group.name)
                        .font(.body.weight(.semibold))
                    if selectedCount > 0 {
                        Text("已选 \(selectedCount)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color(nsColor: .controlAccentColor)))
                    }
                    Spacer(minLength: 4)
                    Text("\(group.options.count) 项")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(selectedCount > 0 ? 0.07 : 0.035))
                )
            }
            .buttonStyle(.plain)
            .help(expanded ? "收起 \(group.name)" : "展开 \(group.name)")

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(group.options, id: \.self) { option in
                        finishingChip(option, in: group.name)
                    }
                    addRow(
                        placeholder: "在「\(group.name)」下新增，例如 彩虹膜",
                        text: Binding(
                            get: { newGroupOptions[group.name] ?? "" },
                            set: { newGroupOptions[group.name] = $0 }
                        ),
                        button: "添加"
                    ) {
                        addFinishingOption(in: group.name)
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private func toggleGroup(_ name: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if expandedGroups.contains(name) {
                expandedGroups.remove(name)
            } else {
                expandedGroups.insert(name)
            }
        }
    }

    // MARK: - 统一选择区

    private struct SelectedItem: Identifiable, Hashable {
        let id: String
        let label: String
        let symbol: String
        let kind: Kind
        enum Kind: Hashable { case box, paper, finishing, styleFinishing }
    }

    private var selectedItems: [SelectedItem] {
        var items: [SelectedItem] = []
        if !plan.boxType.isEmpty {
            items.append(SelectedItem(id: "box-\(plan.boxType)", label: plan.boxType, symbol: "shippingbox", kind: .box))
        }
        for item in plan.paperItems where !item.paper.isEmpty {
            items.append(SelectedItem(
                id: "paper-\(item.style)",
                label: "\(item.style)·\(item.paper)",
                symbol: "doc.text",
                kind: .paper
            ))
        }
        for item in plan.finishing {
            items.append(SelectedItem(
                id: "fin-\(item)",
                label: finishingName(item),
                symbol: "sparkles",
                kind: .finishing
            ))
        }
        for (style, options) in plan.finishingByStyle {
            for option in options {
                items.append(SelectedItem(
                    id: "styleFin-\(style)-\(option)",
                    label: "\(style)·\(finishingName(option))",
                    symbol: "sparkles.rectangle.stack",
                    kind: .styleFinishing
                ))
            }
        }
        return items
    }

    @ViewBuilder
    private var unifiedSelectionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("当前方案", systemImage: "checklist")
                        .font(.headline)
                    Spacer()
                    if !selectedItems.isEmpty {
                        Button("全部清除", role: .destructive) {
                            plan.boxType = ""
                            plan.paper = ""
                            plan.paperItems = []
                            plan.finishing = []
                            plan.finishingByStyle = [:]
                            commit()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                if selectedItems.isEmpty {
                    Text("还没有选盒型、子规格用纸或后工序。上面的选择会出现在这里，可随时点 × 移除。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: summaryColumns, alignment: .leading, spacing: 8) {
                        ForEach(selectedItems) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Image(systemName: item.symbol)
                                    .font(.caption2)
                                    .frame(width: 13)
                                Text(item.label)
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .help(item.label)
                                Spacer(minLength: 2)
                                Button {
                                    removeSelected(item)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                .help("移除 \(item.label)")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(nsColor: .controlAccentColor).opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }

                // 自定义选项统一删除入口
                let customAll = store.customBoxes.map { ("盒型", $0) }
                    + store.customFinishingGroups.map { ("后工序分组", $0) }
                    + store.customFinishing.map { ("自定义后工序", $0) }
                    + store.customFinishingByGroup.flatMap { group, options in options.map { ("\(group)后工序", $0) } }
                    + store.customPapers.map { ("用纸", $0) }
                    + store.customStylesByBox.flatMap { box, styles in styles.map { ("\(box)子规格", $0) } }
                if !customAll.isEmpty {
                    Divider()
                    Text("自定义选项（点 × 删除，不影响已选工单）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: summaryColumns, alignment: .leading, spacing: 6) {
                        ForEach(Array(customAll.enumerated()), id: \.offset) { _, entry in
                            let (category, value) = entry
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(category): \(value)")
                                    .font(.caption2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                Spacer(minLength: 2)
                                Button {
                                    removeCustom(category: category, value: value)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                .help("删除自定义 \(category) \(value)")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
            .padding(4)
        }
    }

    // MARK: - 工艺总结输出

    /// 供复制/导出的纯文本，字段与上面每一步的选择一一对应。
    private var summaryText: String {
        var lines: [String] = ["工艺总结", "────────────────"]
        lines.append("盒型：\(plan.boxType.isEmpty ? "未选择" : plan.boxType)")
        if plan.paperItems.isEmpty {
            lines.append("子规格用纸：未填写")
        } else {
            lines.append("子规格用纸：")
            for item in plan.paperItems {
                lines.append("  · \(item.style)：\(item.paper.isEmpty ? "未选用纸" : item.paper)")
            }
        }
        if plan.finishing.isEmpty {
            lines.append("通用后工序：未选择")
        } else {
            lines.append("通用后工序：\(plan.finishing.map { finishingName($0) }.joined(separator: "、"))")
        }
        for item in plan.paperItems {
            guard let styleFinishing = plan.finishingByStyle[item.style] else { continue }
            lines.append("  · \(item.style) 专用后工序：\(styleFinishing.isEmpty ? "不做" : styleFinishing.map { finishingName($0) }.joined(separator: "、"))")
        }
        let trimmedNote = plan.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            lines.append("备注：\(trimmedNote)")
        }
        if job?.waiveProcess == true {
            lines.append("说明：本工单已标记为不需要做工艺")
        }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private var summaryCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("工艺总结输出", systemImage: "doc.text")
                        .font(.headline)
                    Spacer(minLength: 6)
                    Button {
                        copySummary()
                    } label: {
                        Label(copyFeedback ? "已复制" : "复制文字",
                              systemImage: copyFeedback ? "checkmark.circle.fill" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button {
                        exportSummary()
                    } label: {
                        Label("保存为 TXT", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(summaryText)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                    .padding(10)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    }
            }
            .padding(4)
        }
    }

    private func copySummary() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(summaryText, forType: .string)
        copyFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copyFeedback = false
        }
    }

    private func exportSummary() {
        let panel = NSSavePanel()
        panel.title = "保存工艺总结"
        panel.nameFieldStringValue = "工艺总结.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try summaryText.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            actionError = "保存失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 通用 chip

    @ViewBuilder
    private func choiceChip(_ label: String, isOn: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? tint : Color.secondary)
                    .frame(width: 14)
                Text(label)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isOn ? tint.opacity(0.12) : Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isOn ? tint.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .help(label)
    }

    // MARK: - 后工序选项（组内新增 / 单项删除）

    @ViewBuilder
    private func finishingChip(_ option: String, in group: String) -> some View {
        let applied = finishingTargets(for: option)
        let isOn = !applied.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? Color.green : Color.secondary)
                    .frame(width: 14)
                Text(option)
                    .font(.caption.weight(isOn ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if isOn {
                    Text(applied.sorted().joined(separator: "、"))
                        .font(.caption2)
                        .foregroundStyle(.green)
                        .lineLimit(1)
                }
                Button {
                    deleteFinishingOption(option, in: group)
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("从本单方案去掉「\(option)」")
            }

            // 每个规格一个标签，点一下即切换该工序在这个规格上的应用。
            LazyVGrid(columns: chipColumns, alignment: .leading, spacing: 6) {
                ForEach(finishingStyles, id: \.self) { target in
                    let on = isFinishing(option, appliedTo: target)
                    Button {
                        toggleFinishing(option, for: target)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(on ? Color.green : Color.secondary)
                                .font(.caption2)
                            Text(target == "通用" ? "通用（所有规格）" : target)
                                .font(.caption2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(on ? Color.green.opacity(0.12) : Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(on ? "点一下取消「\(option)」在\(target)的应用" : "点一下让 \(target) 应用「\(option)」")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(isOn ? Color.green.opacity(0.05) : Color.primary.opacity(0.02))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isOn ? Color.green.opacity(0.25) : Color.primary.opacity(0.08), lineWidth: 0.5)
        }
    }

    private func addFinishingOption(in group: String) {
        let value = (newGroupOptions[group] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        store.addCustomFinishing(value, to: group)
        if !plan.finishing.contains(value) { plan.finishing.append(value) }
        newGroupOptions[group] = ""
        commit()
    }

    private func deleteFinishingOption(_ option: String, in group: String) {
        // Removing a finishing choice on this job must not hide it for every other job.
        plan.finishing.removeAll { $0 == option }
        for style in plan.finishingByStyle.keys {
            plan.finishingByStyle[style]?.removeAll { $0 == option }
        }
        commit()
    }

    // MARK: - 操作

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("工艺方案")
                .font(.headline)
            Text("先选盒型 → 选子规格并各自选用纸 → 选后工序。完成清单会据此判断工艺是否就绪。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func addFinishingGroup() {
        let value = newFinishingGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        store.addCustomFinishingGroup(value)
        expandedGroups.insert(value)
        newFinishingGroup = ""
    }

    private func removeSelected(_ item: SelectedItem) {
        switch item.kind {
        case .box:
            plan.boxType = ""
            plan.paperItems = []
        case .paper:
            let style = String(item.id.dropFirst("paper-".count))
            if let index = plan.paperItems.firstIndex(where: { $0.style == style }) {
                plan.paperItems[index].paper = ""
            }
        case .finishing:
            let option = String(item.id.dropFirst("fin-".count))
            plan.finishing.removeAll { $0 == option }
        case .styleFinishing:
            let parts = item.id.dropFirst("styleFin-".count)
                .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                let style = String(parts[0])
                var list = plan.finishingByStyle[style] ?? []
                list.removeAll { $0 == String(parts[1]) }
                if list.isEmpty { plan.finishingByStyle.removeValue(forKey: style) }
                else { plan.finishingByStyle[style] = list }
            }
        }
        commit()
    }

    private func removeCustom(category: String, value: String) {
        if category == "后工序分组" {
            store.removeCustomFinishingGroup(value)
            commit()
            return
        }
        if category.hasSuffix("子规格") {
            let box = String(category.dropLast("子规格".count))
            store.removeCustomStyle(value, for: box)
            plan.paperItems.removeAll { $0.style == value }
        } else if category.hasSuffix("后工序") {
            let group = String(category.dropLast("后工序".count))
            if group == "自定义" {
                store.removeCustomFinishing(value)
            } else {
                store.removeCustomFinishing(value, from: group)
            }
            plan.finishing.removeAll { $0 == value }
        } else {
            switch category {
            case "盒型": store.removeCustomBox(value)
            case "用纸": store.removeCustomPaper(value)
            default: break
            }
        }
        commit()
    }

    private func addCustomBox() {
        let value = newBox.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        store.addCustomBox(value)
        plan.boxType = value
        plan.paperItems = []
        commit()
        newBox = ""
    }

    /// 切换子规格：选中则加一行，取消则移除该行。
    private func toggleStyle(_ style: String) {
        if let index = plan.paperItems.firstIndex(where: { $0.style == style }) {
            plan.paperItems.remove(at: index)
            plan.finishingByStyle.removeValue(forKey: style)
        } else {
            plan.paperItems.append(PaperItem(style: style))
        }
        commit()
    }

    private func addCustomStyle() {
        let value = newStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !plan.boxType.isEmpty else { return }
        store.addCustomStyle(value, for: plan.boxType)
        if !plan.paperItems.contains(where: { $0.style == value }) {
            plan.paperItems.append(PaperItem(style: value))
        }
        commit()
        newStyle = ""
    }

    private func addCustomPaper() {
        let value = newPaper.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        store.addCustomPaper(value)
        // 若已选了子规格，把新用纸填到第一个未填的规格，省去再选一次。
        if let index = plan.paperItems.firstIndex(where: { $0.paper.isEmpty }) {
            plan.paperItems[index].paper = value
        }
        commit()
        newPaper = ""
    }

    private func addCustomFinishing() {
        let value = newFinishing.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        store.addCustomFinishing(value)
        store.unhideFinishingOption(value) // 重新添加被隐藏的同名项时自动恢复
        if !plan.finishing.contains(value) {
            plan.finishing.append(value)
        }
        commit()
        newFinishing = ""
    }

    private func load() {
        guard let job else { return }
        plan = job.processPlan
        plan.migrateLegacy()
        actionError = nil
        // 默认展开有已选项的分组，避免一进来找不到自己选过的子项。
        expandedGroups = Set(groups.filter { group in
            group.options.contains { option in
                plan.finishing.contains(option)
                    || plan.finishingByStyle.values.contains { $0.contains(option) }
            }
        }.map(\.name))
    }

    private func commit() {
        guard var job else { return }
        job.processPlan = plan
        do {
            try store.save(job)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }
}
