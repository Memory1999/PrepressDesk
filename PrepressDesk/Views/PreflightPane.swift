import SwiftUI

/// Runs PDF preflight on the PDF assets of a job and lists the findings.
/// Results are computed off the main thread and cached per file hash + spec.
struct PreflightPane: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore

    @State private var results: [(asset: JobAsset, issues: [PreflightIssue])] = []
    @State private var isChecking = false
    @State private var spec = PrintSpec.default
    @State private var checks = PreflightChecks.all
    @State private var customer = ""
    @State private var checkTask: Task<Void, Never>?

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
            run()
        }
        .onChange(of: assetSignature) { _, _ in run() }
        .onDisappear { checkTask?.cancel() }
    }

    /// Changes when a PDF is added, removed or renamed, so a rename refreshes the pane.
    private var assetSignature: String {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return "" }
        return job.assets
            .filter { PDFPreflight.isPDF(fileName: $0.fileName) }
            .map { "\($0.id)|\($0.sha256)|\($0.fileName)|\($0.slot.rawValue)" }
            .joined(separator: ",")
    }

    private func content(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: 12) {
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
                    run(force: true)
                } label: {
                    Label("重新检查", systemImage: "arrow.clockwise")
                }
                .disabled(isChecking)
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
                    store.setPreflightChecks(new)
                    run(force: true)
                }
            } label: {
                Label("检查项目（已选 \(checks.selectedCount)/5）", systemImage: "checklist")
                    .font(.subheadline)
            }

            if isChecking {
                HStack {
                    ProgressView()
                    Text("正在检查 PDF…").foregroundStyle(.secondary)
                }
            }

            if !isChecking && results.isEmpty {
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
                        ForEach(results, id: \.asset.id) { entry in
                            fileCard(entry, job: job)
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
    private func fileCard(
        _ entry: (asset: JobAsset, issues: [PreflightIssue]),
        job: Job
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label {
                        Text(entry.asset.fileName)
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
                        store.open(jobID: job.id, assetID: entry.asset.id)
                    } label: {
                        Label("打开原文件", systemImage: "arrow.up.forward.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        store.reveal(jobID: job.id, assetID: entry.asset.id)
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                ForEach(entry.issues) { issue in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol(for: issue.severity))
                            .foregroundStyle(tint(for: issue.severity))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(issue.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(tint(for: issue.severity))
                            Text(issue.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(4)
        }
        .contextMenu {
            Button("打开原文件") {
                store.open(jobID: job.id, assetID: entry.asset.id)
            }
            Button("在访达中显示") {
                store.reveal(jobID: job.id, assetID: entry.asset.id)
            }
            Divider()
            Button("复制路径") {
                if let url = store.assetURL(asset: entry.asset, job: job) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                }
            }
        }
    }

    private func run(force: Bool = false) {
        guard let job = store.jobs.first(where: { $0.id == jobID }) else { return }
        customer = job.customer
        spec = store.printSpec(for: job.customer)
        let pdfs = job.assets.filter { PDFPreflight.isPDF(fileName: $0.fileName) }
        let urls: [(JobAsset, URL)] = pdfs.compactMap { asset -> (JobAsset, URL)? in
            guard let url = store.storedItemURL(job: job, slot: asset.slot, relativePath: asset.fileName) else { return nil }
            return (asset, url)
        }
        // Reuse the shared cache (by content hash) so a rename never loses results.
        var cached: [(JobAsset, [PreflightIssue])] = []
        var missing: [(JobAsset, URL)] = []
        for (asset, url) in urls {
            if !force, let issues = store.preflightCache[asset.sha256] {
                cached.append((asset, issues))
            } else {
                missing.append((asset, url))
            }
        }
        checkTask?.cancel()
        results = cached
        guard !missing.isEmpty else {
            isChecking = false
            return
        }

        let capturedSpec = spec
        let capturedChecks = checks
        isChecking = true
        checkTask = Task.detached(priority: .utility) {
            var output: [(String, [PreflightIssue])] = []
            for (asset, url) in missing {
                guard !Task.isCancelled else { return }
                let issues = PDFPreflight.check(file: url, spec: capturedSpec, checks: capturedChecks)
                output.append((asset.sha256, issues))
            }
            let final = output
            await MainActor.run {
                guard !Task.isCancelled else { return }
                var merged = cached
                for (key, issues) in final {
                    self.store.preflightCache[key] = issues
                    if let asset = urls.first(where: { $0.0.sha256 == key })?.0 {
                        merged.append((asset, issues))
                    }
                }
                self.results = merged
                self.isChecking = false
            }
        }
    }

    private func fileName(_ relative: String) -> String {
        (relative as NSString).lastPathComponent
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
