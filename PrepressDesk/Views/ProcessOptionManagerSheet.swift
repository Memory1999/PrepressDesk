import SwiftUI

/// 工艺面板的统一「管理选项」弹窗：盒型、用纸、子规格、后工序的添加/改名/删除都集中在这里。
/// 改名和删除先记在弹窗草稿里，点「保存」才写入；新增、恢复与删除自定义分组立即生效。
struct ProcessOptionManagerSheet: View {
    enum Mode: Identifiable, Equatable {
        case styles(String)
        case finishing
        case all

        var id: String {
            switch self {
            case .styles(let boxType): return "styles:\(boxType)"
            case .finishing: return "finishing"
            case .all: return "all"
            }
        }
    }

    let mode: Mode
    /// 当前工单的盒型，用于子规格页。
    let boxType: String
    let renameStyle: (String, String) -> Bool
    let deleteStyle: (String) -> Void
    let renameFinishing: (String, String, String) -> Bool
    let deleteFinishing: (String, String) -> Void

    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    private enum Tab: String, CaseIterable, Identifiable {
        case styles = "子规格"
        case finishing = "后工序"
        case basics = "盒型与用纸"
        var id: String { rawValue }
    }
    private struct Row: Identifiable {
        let id = UUID()
        var original: String?
        let group: String
        var text: String
    }
    private struct DeletedRow {
        let original: String
        let group: String
    }

    @State private var tab: Tab = .styles
    @State private var styleRows: [Row] = []
    @State private var finishingRows: [Row] = []
    @State private var deletedStyles: [String] = []
    @State private var deletedFinishing: [DeletedRow] = []
    @State private var errorMessage: String?
    @State private var loaded = false

    @State private var newStyleInput = ""
    @State private var newBoxInput = ""
    @State private var newPaperInput = ""
    @State private var newFinishingInput = ""
    @State private var newFinishingGroupPick = "自定义"
    @State private var newFinishingGroupInput = ""

    private var activeBoxType: String {
        if case .styles(let box) = mode, !box.isEmpty { return box }
        return boxType
    }

    private var allGroupNames: [String] {
        ProcessPlan.finishingGroups.map(\.name) + store.customFinishingGroups + ["自定义"]
    }

    private var visibleFinishingGroups: [String] {
        let order = allGroupNames + finishingRows.map(\.group)
        var seen = Set<String>()
        return order.filter { group in
            finishingRows.contains(where: { $0.group == group }) && seen.insert(group).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("管理选项").font(.title3.weight(.semibold))
                Text("改名、删除点「保存」生效；新增选项、恢复已移除项和删除自定义分组立即生效。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Group {
                switch tab {
                case .styles: stylesTab
                case .finishing: finishingTab
                case .basics: basicsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack {
                Text("共 \(styleRows.count + finishingRows.count) 项可编辑").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 680, minHeight: 480, maxHeight: 640)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            switch mode {
            case .styles: tab = .styles
            case .finishing: tab = .finishing
            case .all: tab = .basics
            }
            reloadStyles()
            reloadFinishing()
        }
    }

    // MARK: - 子规格页
    @ViewBuilder
    private var stylesTab: some View {
        let box = activeBoxType
        if box.isEmpty {
            message("先在工艺面板选一个盒型，再到「子规格」页管理该盒型的子规格按钮。")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("「\(box)」的子规格按钮").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if styleRows.isEmpty {
                        Text("还没有子规格按钮，可在下面新增。").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(styleRows) { row in
                            rowView(row, onDelete: { deleteStyleRow(row) })
                        }
                    }
                    Divider()
                    HStack(spacing: 6) {
                        TextField("新增子规格，例如 小盒", text: $newStyleInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addStyleOption() }
                        Button("添加子规格") { addStyleOption() }
                            .disabled(newStyleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    let hidden = store.hiddenStylesByBox[box] ?? []
                    if !hidden.isEmpty {
                        Divider()
                        Text("已移除的子规格（点 + 恢复）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ChipList(items: hidden) { style in
                            Button { restoreStyle(style, for: box) } label: {
                                Label(style, systemImage: "plus.circle").font(.caption2)
                            }
                            .buttonStyle(.borderless).help("恢复子规格「\(style)」")
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(panelBackground)
        }
    }

    // MARK: - 后工序页
    @ViewBuilder
    private var finishingTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("新增后工序选项").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker("分组", selection: $newFinishingGroupPick) {
                            ForEach(groupPickerChoices, id: \.self) { group in
                                Text(group).tag(group)
                            }
                        }
                        .labelsHidden().frame(width: 120)
                        TextField("例如 丝印UV", text: $newFinishingInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addFinishingOption() }
                        Button("添加后工序") { addFinishingOption() }
                            .disabled(newFinishingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack(spacing: 6) {
                        TextField("新建后工序分组，例如 表面处理", text: $newFinishingGroupInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addFinishingGroup() }
                        Button("新建分组") { addFinishingGroup() }
                            .disabled(newFinishingGroupInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !store.customFinishingGroups.isEmpty {
                        Text("自定义分组（可删除，组内选项会保留到「自定义」）")
                            .font(.caption2).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)],
                                  alignment: .leading, spacing: 5) {
                            ForEach(store.customFinishingGroups, id: \.self) { group in
                                HStack(spacing: 4) {
                                    Text(group).font(.caption2).lineLimit(1)
                                    Spacer(minLength: 2)
                                    Button { removeGroup(group) } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("删除自定义分组「\(group)」")
                                }
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(Color.primary.opacity(0.035)))
                            }
                        }
                    }
                }
                Divider()
                if finishingRows.isEmpty {
                    Text("还没有后工序按钮，可在上面新增。").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(visibleFinishingGroups, id: \.self) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(finishingRows.filter { $0.group == group }) { row in
                                rowView(row, onDelete: { deleteFinishingRow(row) })
                            }
                        }
                    }
                }
                if !store.hiddenFinishingOptions.isEmpty {
                    Divider()
                    Text("已移除的后工序选项（点 + 恢复）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ChipList(items: store.hiddenFinishingOptions) { option in
                        Button { restoreFinishing(option) } label: {
                            Label(option, systemImage: "plus.circle").font(.caption2)
                        }
                        .buttonStyle(.borderless).help("恢复后工序选项「\(option)」")
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(panelBackground)
        .onChange(of: store.customFinishingGroups) { _, _ in
            if !allGroupNames.contains(newFinishingGroupPick) {
                newFinishingGroupPick = "自定义"
            }
        }
    }

    private var groupPickerChoices: [String] {
        var names = allGroupNames
        if !names.contains(newFinishingGroupPick), !newFinishingGroupPick.isEmpty {
            names.append(newFinishingGroupPick)
        }
        return names
    }

    // MARK: - 盒型与用纸页
    @ViewBuilder
    private var basicsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("自定义盒型").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("新增盒型，例如 飞机盒", text: $newBoxInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addBoxOption() }
                        Button("添加盒型") { addBoxOption() }
                            .disabled(newBoxInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if store.customBoxes.isEmpty {
                        Text("还没有自定义盒型。").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)],
                                  alignment: .leading, spacing: 5) {
                            ForEach(store.customBoxes, id: \.self) { value in
                                customChip(value) { store.removeCustomBox(value) }
                            }
                        }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("自定义用纸").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("新增用纸，例如 350G镭射银", text: $newPaperInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addPaperOption() }
                        Button("添加用纸") { addPaperOption() }
                            .disabled(newPaperInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if store.customPapers.isEmpty {
                        Text("还没有自定义用纸。").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)],
                                  alignment: .leading, spacing: 5) {
                            ForEach(store.customPapers, id: \.self) { value in
                                customChip(value) { store.removeCustomPaper(value) }
                            }
                        }
                    }
                }
                Text("内置盒型、用纸不在这里删除；自定义项删除后不影响历史工单。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(panelBackground)
    }

    // MARK: - 通用组件
    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(24)
            .background(panelBackground)
    }

    private func customChip(_ label: String, onDelete: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption2).lineLimit(1).help(label)
            Spacer(minLength: 2)
            Button(action: onDelete) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("从常用列表删除「\(label)」，不改动已选工单")
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(0.035)))
    }

    private func rowView(_ row: Row, onDelete: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            TextField("名称", text: rowBinding(row.id, isStyle: row.group.isEmpty))
                .textFieldStyle(.roundedBorder)
            Button(action: onDelete) {
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("从常用按钮中删除「\(row.original ?? row.text)」")
        }
    }

    private func rowBinding(_ id: UUID, isStyle: Bool) -> Binding<String> {
        Binding(
            get: {
                if isStyle { return styleRows.first(where: { $0.id == id })?.text ?? "" }
                return finishingRows.first(where: { $0.id == id })?.text ?? ""
            },
            set: { value in
                if isStyle {
                    guard let index = styleRows.firstIndex(where: { $0.id == id }) else { return }
                    styleRows[index].text = value
                } else {
                    guard let index = finishingRows.firstIndex(where: { $0.id == id }) else { return }
                    finishingRows[index].text = value
                }
            }
        )
    }

    private func deleteStyleRow(_ row: Row) {
        styleRows.removeAll { $0.id == row.id }
        if let original = row.original { deletedStyles.append(original) }
    }

    private func deleteFinishingRow(_ row: Row) {
        finishingRows.removeAll { $0.id == row.id }
        if let original = row.original { deletedFinishing.append(DeletedRow(original: original, group: row.group)) }
    }

    // MARK: - 新增 / 恢复
    private func addStyleOption() {
        let value = newStyleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let box = activeBoxType
        guard !value.isEmpty, !box.isEmpty else { return }
        let before = store.styles(for: box)
        store.addCustomStyle(value, for: box)
        guard store.styles(for: box).contains(value) else {
            errorMessage = "「\(value)」已存在或名称无效。"
            return
        }
        if !before.contains(value) {
            styleRows.append(Row(original: value, group: "", text: value))
        }
        newStyleInput = ""
        errorMessage = nil
    }

    private func restoreStyle(_ style: String, for box: String) {
        store.unhideStyleOption(style, for: box)
        if store.styles(for: box).contains(style),
           !styleRows.contains(where: { $0.original == style }) {
            styleRows.append(Row(original: style, group: "", text: style))
        }
        errorMessage = nil
    }

    private func addFinishingOption() {
        let value = newFinishingInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let group = allGroupNames.contains(newFinishingGroupPick) ? newFinishingGroupPick : "自定义"
        let before = store.finishingOptions(in: group)
        if group == "自定义" {
            store.addCustomFinishing(value)
        } else {
            store.addCustomFinishing(value, to: group)
        }
        guard store.finishingOptions(in: group).contains(value) else {
            errorMessage = "「\(value)」已存在或不能加入「\(group)」。"
            return
        }
        if !before.contains(value) {
            finishingRows.append(Row(original: value, group: group, text: value))
        }
        newFinishingInput = ""
        errorMessage = nil
    }

    private func addFinishingGroup() {
        let value = newFinishingGroupInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        guard value != "自定义",
              !ProcessPlan.finishingGroups.contains(where: { $0.name == value }),
              !store.customFinishingGroups.contains(value) else {
            errorMessage = "分组「\(value)」已存在或名称无效。"
            return
        }
        store.addCustomFinishingGroup(value)
        newFinishingGroupPick = value
        newFinishingGroupInput = ""
        errorMessage = nil
    }

    private func removeGroup(_ group: String) {
        store.removeCustomFinishingGroup(group)
        reloadFinishing()
        errorMessage = nil
    }

    private func restoreFinishing(_ option: String) {
        store.unhideFinishingOption(option)
        if let group = allGroupNames.first(where: { store.finishingOptions(in: $0).contains(option) }),
           !finishingRows.contains(where: { $0.original == option && $0.group == group }) {
            finishingRows.append(Row(original: option, group: group, text: option))
        }
        errorMessage = nil
    }

    private func addBoxOption() {
        let value = newBoxInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let before = store.customBoxes
        store.addCustomBox(value)
        if store.customBoxes.count > before.count { newBoxInput = ""; errorMessage = nil }
        else { errorMessage = "盒型「\(value)」已存在或名称无效。" }
    }

    private func addPaperOption() {
        let value = newPaperInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let before = store.customPapers
        store.addCustomPaper(value)
        if store.customPapers.count > before.count { newPaperInput = ""; errorMessage = nil }
        else { errorMessage = "用纸「\(value)」已存在或名称无效。" }
    }

    // MARK: - 载入与保存
    private func reloadStyles() {
        guard !activeBoxType.isEmpty else { styleRows = []; return }
        styleRows = store.styles(for: activeBoxType).map {
            Row(original: $0, group: "", text: $0)
        }
    }

    private func reloadFinishing() {
        var next: [Row] = []
        for group in allGroupNames {
            for option in store.finishingOptions(in: group) {
                next.append(Row(original: option, group: group, text: option))
            }
        }
        finishingRows = next
        deletedFinishing = []
    }

    private func save() {
        var failures: [String] = []
        // 子规格：先删除再改名，允许把别的按钮改成刚删掉的名称。
        for original in deletedStyles {
            deleteStyle(original)
        }
        deletedStyles = []
        for index in styleRows.indices {
            guard let original = styleRows[index].original else { continue }
            let new = styleRows[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if new == original { continue }
            if new.isEmpty {
                failures.append("子规格「\(original)」名称不能为空")
                continue
            }
            if renameStyle(original, new) {
                styleRows[index].original = new
                styleRows[index].text = new
            } else {
                failures.append("子规格「\(original)」改为「\(new)」失败（名称重复或无效）")
            }
        }
        // 后工序：同样先删除再改名。
        for item in deletedFinishing {
            deleteFinishing(item.original, item.group)
        }
        deletedFinishing = []
        for index in finishingRows.indices {
            guard let original = finishingRows[index].original else { continue }
            let new = finishingRows[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if new == original { continue }
            if new.isEmpty {
                failures.append("后工序「\(original)」名称不能为空")
                continue
            }
            if renameFinishing(original, new, finishingRows[index].group) {
                finishingRows[index].original = new
                finishingRows[index].text = new
            } else {
                failures.append("后工序「\(original)」改为「\(new)」失败（名称重复或无效）")
            }
        }
        if failures.isEmpty {
            dismiss()
        } else {
            errorMessage = failures.joined(separator: "；")
        }
    }
}

/// 弹窗内自动折行的简单标签流（不依赖面板私有布局）。
private struct ChipList<Item: Hashable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)],
                  alignment: .leading, spacing: 5) {
            ForEach(items, id: \.self) { item in
                content(item)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
