import SwiftUI

struct CustomerField: View {
    @Binding var text: String
    var libraryNames: [String]
    var defaultCustomer: String = JobDefaults.customer
    var prompt: String = "客户"
    var plain: Bool = false
    var onSubmit: () -> Void = {}
    var onPick: (String) -> Void = { _ in }
    var onFocusChange: (Bool) -> Void = { _ in }
    var focusRequest: Int = 0

    @FocusState private var focused: Bool

    private var options: [String] {
        var seen = Set<String>()
        var names: [String] = []
        func append(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return }
            names.append(name)
        }
        append(defaultCustomer)
        let extras = libraryNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for name in extras {
            append(name)
        }
        return names
    }

    var body: some View {
        HStack(spacing: 4) {
            field
            .onChange(of: focused) { _, isFocused in
                onFocusChange(isFocused)
            }
            .onChange(of: focusRequest) { _, _ in
                focused = true
            }
            Menu {
                ForEach(options, id: \.self) { name in
                    Button(name) {
                        text = name
                        onPick(name)
                    }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.body)
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("选择客户")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var field: some View {
        if plain {
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit(onSubmit)
        } else {
            TextField(prompt, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(onSubmit)
        }
    }
}

/// Material / stock field with a dropdown of common carton stocks. Users can still
/// type any custom value; the menu only offers quick presets.
struct MaterialField: View {
    @Binding var text: String
    var width: CGFloat = 120
    var onFocusChange: (Bool) -> Void = { _ in }
    var onSubmit: () -> Void = {}

    /// Common carton / gift-box stocks. Grouped by family for scanning.
    static let presets: [String] = [
        "250G单铜", "300G单铜", "350G单铜", "400G单铜",
        "250G双铜", "300G双铜", "350G双铜",
        "325G镭射银", "300G镭射金", "镭射银卡", "镭射金卡",
        "300G白卡", "350G白卡", "400G白卡",
        "灰底白板", "白底白板", "250G牛卡",
        "金银卡纸", "PET银卡", "触感纸", "大地纸",
        "E瓦", "F瓦", "B瓦", "三层瓦楞", "五瓦楞",
        "面纸250G单铜+坑纸", "面纸300G单铜+坑纸", "面纸350G单铜+坑纸"
    ]

    @FocusState private var focused: Bool

    private var options: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func append(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return }
            result.append(name)
        }
        // Keep the current value at the top when it is a custom one.
        append(text)
        for preset in Self.presets { append(preset) }
        return result
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $text, prompt: Text("选填"))
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
                .focused($focused)
                .onSubmit(onSubmit)
            Menu {
                ForEach(options, id: \.self) { name in
                    Button(name) { text = name }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.body)
                    .frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("选择常用材质")
        }
        .onChange(of: focused) { _, isFocused in onFocusChange(isFocused) }
    }
}

struct StatusPill: View {
    var title: String
    var tint: Color
    var quiet: Bool = false

    var body: some View {
        Text(title)
            .font(.caption2.weight(quiet ? .regular : .semibold))
            .foregroundStyle(quiet ? Color.secondary : tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(quiet ? Color.primary.opacity(0.06) : tint.opacity(0.18)))
            .fixedSize()
    }
}

struct SlotStatusDot: View {
    var slot: Slot
    var fill: SlotFill

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(label)
            .accessibilityLabel(label)
    }

    private var label: String {
        switch fill {
        case .present: return "\(slot.title)，已有文件"
        case .waived: return "\(slot.title)，不需要"
        case .missing: return "\(slot.title)，还没有"
        }
    }

    private var color: Color {
        switch fill {
        case .present:
            return Color.primary.opacity(0.82)
        case .waived:
            return Color.green.opacity(0.55)
        case .missing:
            return Color.orange
        }
    }
}

struct CompletedBadge: View {
    var prominent = false

    var body: some View {
        Text("已完成")
            .font(prominent ? .title3.weight(.semibold) : .caption.weight(.semibold))
            .foregroundStyle(.green)
            .padding(.horizontal, prominent ? 14 : 8)
            .padding(.vertical, prominent ? 6 : 2)
            .background(Capsule().fill(Color.green.opacity(prominent ? 0.18 : 0.16)))
            .accessibilityLabel("已完成")
    }
}
