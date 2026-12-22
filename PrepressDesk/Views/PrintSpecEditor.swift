import SwiftUI

/// Edits the press specification for one customer. Specs are advisory and the press
/// house's ICC and TAC limits remain the authoritative numbers.
struct PrintSpecEditor: View {
    @EnvironmentObject private var store: LibraryStore

    @State private var customer = ""
    @State private var spec = PrintSpec.default

    private var customerOptions: [String] {
        var seen = Set<String>()
        var names: [String] = []
        func append(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return }
            names.append(name)
        }
        append(customer)
        append(store.defaultCustomer)
        for name in store.jobs.map(\.customer).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            append(name)
        }
        return names
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("客户")
                    .frame(width: 64, alignment: .leading)
                Menu {
                    ForEach(customerOptions, id: \.self) { name in
                        Button(name) { selectCustomer(name) }
                    }
                } label: {
                    HStack {
                        Text(customer.isEmpty ? "选择客户" : customer)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
            }

            HStack {
                Text("目标 ICC")
                    .frame(width: 64, alignment: .leading)
                TextField("例如 FOGRA39 / 印刷厂提供", text: $spec.iccName)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("TAC 上限")
                    .frame(width: 64, alignment: .leading)
                TextField("300", value: $spec.tacLimit, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Text("%").foregroundStyle(.secondary)
            }

            HStack {
                Text("出血")
                    .frame(width: 64, alignment: .leading)
                TextField("3", value: $spec.bleedMM, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Text("mm").foregroundStyle(.secondary)
            }

            HStack {
                Text("最小字号")
                    .frame(width: 64, alignment: .leading)
                TextField("6", value: $spec.minFontPT, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Text("pt").foregroundStyle(.secondary)
            }

            HStack {
                Text("备注")
                    .frame(width: 64, alignment: .leading)
                TextField("选填", text: $spec.note)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Button("保存规范") {
                    store.updatePrintSpec(spec, for: customer)
                }
                .disabled(customer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("恢复默认") {
                    spec = .default
                    store.resetPrintSpec(for: customer)
                }
                .disabled(customer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Text("PDF 预检以这里的值为准；TAC、GCR 与专色仍建议用印刷厂 ICC 在专业软件中复核。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            if customer.isEmpty { customer = store.defaultCustomer }
            selectCustomer(customer)
        }
    }

    private func selectCustomer(_ name: String) {
        customer = name
        spec = store.printSpec(for: name)
    }
}
