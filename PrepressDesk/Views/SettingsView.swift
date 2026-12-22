import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var defaultCustomer = ""
    @State private var dieLine = ""
    @State private var process = ""
    @State private var output = ""
    @State private var workOrder = ""
    @State private var enabled = true
    @State private var hour = 17
    @State private var minute = 30

    var body: some View {
        Form {
            Section("库") {
                Text(store.libraryURL?.path ?? "未选择")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Button("更换…") {
                    store.chooseLibrary()
                }
            }

            Section("默认客户") {
                TextField("客户名称", text: $defaultCustomer)
                    .textFieldStyle(.roundedBorder)
                Button("保存默认客户") {
                    store.updateDefaultCustomer(defaultCustomer)
                    defaultCustomer = store.defaultCustomer
                }
                Text("拖入新文件自动建单、新建工单时会预填这个客户。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("文件名归类") {
                TextField("刀线", text: $dieLine, prompt: Text("刀线, 刀模, die, cut"))
                TextField("工艺", text: $process, prompt: Text("工艺"))
                TextField("输出", text: $output, prompt: Text("输出, 印刷"))
                TextField("工单", text: $workOrder, prompt: Text("工单"))
                HStack {
                    Button("保存规则") {
                        store.updateSlotRules(SlotRules(
                            dieLine: split(dieLine),
                            process: split(process),
                            output: split(output),
                            workOrder: split(workOrder)
                        ))
                    }
                    Button("恢复默认") {
                        store.resetSlotRules()
                        loadRules()
                    }
                }
            }

            Section("印刷规范（用于 PDF 预检）") {
                PrintSpecEditor()
                    .environmentObject(store)
            }

            Section("每日提醒") {
                Toggle("每天提醒未完成的工单", isOn: $enabled)
                Stepper("小时：\(hour)", value: $hour, in: 0...23)
                Stepper("分钟：\(minute)", value: $minute, in: 0...59)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear {
            defaultCustomer = store.defaultCustomer
            loadRules()
            enabled = store.dailyReminderEnabled
            hour = store.reminderHour
            minute = store.reminderMinute
        }
        .onChange(of: enabled) { _, _ in pushReminder() }
        .onChange(of: hour) { _, _ in pushReminder() }
        .onChange(of: minute) { _, _ in pushReminder() }
    }

    private func loadRules() {
        dieLine = store.slotRules.dieLine.joined(separator: ", ")
        process = store.slotRules.process.joined(separator: ", ")
        output = store.slotRules.output.joined(separator: ", ")
        workOrder = store.slotRules.workOrder.joined(separator: ", ")
    }

    private func split(_ text: String) -> [String] {
        text.split { $0 == "," || $0 == "，" || $0 == "、" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func pushReminder() {
        store.updateReminder(enabled: enabled, hour: hour, minute: minute)
    }
}
