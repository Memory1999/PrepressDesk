import SwiftUI
import AppKit

/// Runs PDF preflight on the PDF assets of a job and lists the findings.
/// Results are keyed by content hash + spec fingerprint + checks fingerprint
/// (see `PDFPreflight.cacheKey`), so changing the customer spec or checks
/// recomputes automatically while a rename never loses cached results.
struct PreflightPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore

    @State private var checks = PreflightChecks.all
    @State private var actionError: String?
    @State private var exportMessage: String?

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
        .onChange(of: jobID, initial: true) { _, _ in
            checks = store.preflightChecks
            exportMessage = nil
            actionError = nil
            store.refreshPreflight()
        }
        .onChange(of: assetSignature) { _, _ in store.refreshPreflight() }
        .onChange(of: store.preflightChecks) { _, new in
            if checks != new { checks = new }
        }
    }

    /// Changes when a PDF is added, removed, renamed or its content hash changes.
    private var assetSignature: String {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return "" }
        return job.assets
            .filter { PDFPreflight.isPDF(fileName: $0.fileName) }
            .map { "\($0.id)|\($0.sha256)|\($0.fileName)|\($0.slot.rawValue)" }
            .joined(separator: ",")
    }

    private func pdfAssets(_ job: Job) -> [JobAsset] {
        job.assets.filter { PDFPreflight.isPDF(fileName: $0.fileName) }
    }

    private func content(_ job: Job) -> some View {
        let spec = store.printSpec(for: job.customer)
        let pdfs = pdfAssets(job)
        let running = store.isPreflightRunning(for: job)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PDF 预检")
                        .font(.headline)
                    Text("客户规范：\(spec.iccName.isEmpty ? "未设置 ICC" : spec.iccName) · TAC \(Int(spec.tacLimitClamped))% · 出血 \(Self.fmt(spec.bleedMMClamped))mm")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    exportReport(job: job)
                } label: {
                    Label("导出清单", systemImage: "square.and.arrow.up")
                }
                .disabled(pdfs.isEmpty)
                .help("导出逐项预检清单（Markdown）")
                Button {
                    actionError = nil
                    store.refreshPreflight(force: true)
                } label: {
                    Label("重新检查", systemImage: "arrow.clockwise")
                }
                .disabled(running)
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("RGB 颜色", isOn: $checks.rgb)
                    Toggle("缺失字体", isOn: $checks.fonts)
                    Toggle("出血不足", isOn: $checks.bleed)
                    Toggle("低分辨率图片", isOn: $checks.lowRes)
                    Toggle("制作软件 / AI 版本", isOn: $checks.authoring)
                    HStack(spacing: 12) {
                        Button("一键全选") { checks = .all }
                        Button("全部取消") { checks = .none }
                        Spacer(minLength: 0)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.top, 6)
                .onChange(of: checks) { _, new in
                    guard new != store.preflightChecks else { return }
                    store.setPreflightChecks(new)
                }
            } label: {
                Label("检查项目（已选 \(checks.selectedCount)/5）", systemImage: "checklist")
                    .font(.subheadline)
            }

            if let message = actionError ?? exportMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(actionError != nil ? .red : .secondary)
                    .textSelection(.enabled)
            }

            if running {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在检查 PDF…").foregroundStyle(.secondary)
                }
            }

            if pdfs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("这张工单还没有 PDF 文件")
                        .foregroundStyle(.secondary)
                    Text("把 PDF 放入任意栏目后即可预检。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(pdfs, id: \.id) { asset in
                            fileCard(asset, job: job, running: running)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func fileCard(_ asset: JobAsset, job: Job, running: Bool) -> some View {
        let issues = store.preflightIssues(for: asset, customer: job.customer)
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label {
                        Text(asset.fileName)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "doc.fill")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                HStack(spacing: 8) {
                    Button {
                        store.open(jobID: job.id, assetID: asset.id)
                    } label: {
                        Label("打开原文件", systemImage: "arrow.up.forward.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        store.reveal(jobID: job.id, assetID: asset.id)
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                if let issues {
                    if issues.isEmpty {
                        Label("未发现需要提示的项", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    }
                    ForEach(issues) { issue in
                        issueRow(issue, asset: asset, job: job)
                    }
                } else if running {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在检查…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("尚未检查")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
        .contextMenu {
            Button("打开原文件") {
                store.open(jobID: job.id, assetID: asset.id)
            }
            Button("在访达中显示") {
                store.reveal(jobID: job.id, assetID: asset.id)
            }
            Divider()
            Button("复制路径") {
                if let url = store.assetURL(asset: asset, job: job) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                }
            }
        }
    }

    @ViewBuilder
    private func issueRow(_ issue: PreflightIssue, asset: JobAsset, job: Job) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol(for: issue.severity))
                    .foregroundStyle(tint(for: issue.severity))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(issue.rule.title)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(tint(for: issue.severity).opacity(0.14))
                            )
                            .foregroundStyle(tint(for: issue.severity))
                        Text(issue.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(tint(for: issue.severity))
                        if !issue.pages.isEmpty {
                            Text(issue.pageSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(issue.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if !issue.evidence.isEmpty {
                        Text("证据：\(issue.evidence)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if issue.rule.needsReview, issue.severity != .info {
                        confirmationRow(issue, asset: asset, job: job)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func confirmationRow(_ issue: PreflightIssue, asset: JobAsset, job: Job) -> some View {
        let confirmed = store.preflightConfirmation(jobID: job.id, assetID: asset.id, rule: issue.rule) != nil
        HStack(spacing: 6) {
            Toggle(isOn: confirmationBinding(job: job, asset: asset, rule: issue.rule)) {
                Text(confirmed ? "已人工确认（不计入待处理）" : "人工确认这一项")
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            if let record = store.preflightConfirmation(jobID: job.id, assetID: asset.id, rule: issue.rule) {
                Text(FileDateText.string(from: record.confirmedAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func confirmationBinding(job: Job, asset: JobAsset, rule: PreflightRule) -> Binding<Bool> {
        Binding(
            get: {
                store.preflightConfirmation(jobID: job.id, assetID: asset.id, rule: rule) != nil
            },
            set: { newValue in
                do {
                    try store.setPreflightConfirmation(
                        jobID: job.id,
                        assetID: asset.id,
                        rule: rule,
                        confirmed: newValue
                    )
                    actionError = nil
                } catch {
                    actionError = error.localizedDescription
                }
            }
        )
    }

    private func exportReport(job: Job) {
        let spec = store.printSpec(for: job.customer)
        let checks = store.preflightChecks
        let results = pdfAssets(job).map { asset in
            (asset: asset, issues: store.preflightIssues(for: asset, customer: job.customer))
        }
        let text = PreflightReport.build(job: job, spec: spec, checks: checks, results: results)
        let panel = NSSavePanel()
        panel.title = "导出逐项预检清单"
        panel.nameFieldStringValue = "\(Self.fileSafe(job.shortLabel.isEmpty ? job.title : job.shortLabel))-预检清单.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            exportMessage = "已导出：\(url.lastPathComponent)"
            actionError = nil
        } catch {
            actionError = "导出失败：\(error.localizedDescription)"
        }
    }

    private static func fileSafe(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "工单" : cleaned
    }

    private func symbol(for severity: PreflightSeverity) -> String {
        switch severity {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "checkmark.circle.fill"
        }
    }

    private func tint(for severity: PreflightSeverity) -> Color {
        switch severity {
        case .error: return .red
        case .warning: return .orange
        case .info: return .green
        }
    }

    private static func fmt(_ value: Double) -> String {
        if value.rounded() == value { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }
}
