import SwiftUI

/// A short prepress sign-off checklist shown before a job is marked done.
/// All items must be checked so a file-complete job cannot be finished by accident.
struct FinishChecklistSheet: View {
    let jobLabel: String
    var gaps: [String] = []
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var bleedChecked = false
    @State private var tacChecked = false
    @State private var assetsChecked = false
    @State private var fontChecked = false

    private var allChecked: Bool {
        bleedChecked && tacChecked && assetsChecked && fontChecked && gaps.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("完成前复核")
                .font(.title2.weight(.semibold))

            Text(jobLabel.isEmpty ? "这张工单" : jobLabel)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Text("逐项核对后再标记完成。检查标准以印刷厂提供的印刷 ICC 与 TAC 上限为准。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button(allChecked ? "取消全选" : "一键全选") {
                    let newValue = !allChecked
                    bleedChecked = newValue
                    tacChecked = newValue
                    assetsChecked = newValue
                    fontChecked = newValue
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }

            if !gaps.isEmpty {
                Text("还缺：\(gaps.joined(separator: "、"))。补齐或标明不需要后才能完成。")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 12) {
                Toggle("出血已人工核对（按印刷厂要求，通常 3mm）", isOn: $bleedChecked)
                Toggle("总墨量 TAC 人工已核，未超过印刷厂上限", isOn: $tacChecked)
                Toggle("最小字号人工已核", isOn: $fontChecked)
                Toggle("字体已转曲、图片已嵌入或链接齐全（人工已核）", isOn: $assetsChecked)
            }
            .font(.body)

            HStack {
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("确认完成") {
                    onConfirm()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!allChecked)
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 520)
    }
}
