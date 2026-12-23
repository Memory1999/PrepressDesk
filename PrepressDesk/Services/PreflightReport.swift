import Foundation

/// Builds the per-item preflight checklist report (Markdown) that can be saved
/// next to the job or sent to the client. Pure and deterministic for self-check.
enum PreflightReport {
    static func build(
        job: Job,
        spec: PrintSpec,
        checks: PreflightChecks,
        results: [(asset: JobAsset, issues: [PreflightIssue]?)]
    ) -> String {
        var lines: [String] = []
        lines.append("# 印前预检清单")
        lines.append("")
        lines.append("- 工单：\(job.customer) / \(job.shortLabel)")
        lines.append("- 客户：\(job.customer)")
        if !job.orderNumber.isEmpty {
            lines.append("- 单号：\(job.orderNumber)")
        }
        lines.append("- 规范：ICC \(spec.iccName.isEmpty ? "未设置" : spec.iccName) · TAC \(Int(spec.tacLimitClamped))% · 出血 \(fmt(spec.bleedMMClamped))mm · 最小字号 \(fmt(spec.minFontPT))pt")
        lines.append("- 检查项：\(checks.selectedRules.map(\.title).joined(separator: "、"))")
        lines.append("- 导出时间：\(timestamp())")
        lines.append("")

        var errorCount = 0
        var warningCount = 0
        var pendingConfirmations = 0
        for entry in results {
            for issue in entry.issues ?? [] {
                switch issue.severity {
                case .error: errorCount += 1
                case .warning: warningCount += 1
                case .info: break
                }
                if issue.rule.needsReview, confirmation(job: job, assetID: entry.asset.id, rule: issue.rule) == nil,
                   issue.severity != .info {
                    pendingConfirmations += 1
                }
            }
        }
        lines.append("## 汇总")
        lines.append("")
        lines.append("- 错误 \(errorCount) 项 · 警告 \(warningCount) 项 · 待人工确认 \(pendingConfirmations) 项")
        lines.append("")

        lines.append("## 逐项清单")
        lines.append("")
        if results.isEmpty {
            lines.append("这张工单还没有 PDF 文件。")
            lines.append("")
        }
        for entry in results {
            lines.append("### \(entry.asset.fileName)")
            lines.append("")
            lines.append("- 栏目：\(entry.asset.slot.title) · 大小：\(entry.asset.byteCount) 字节 · SHA-256：\(entry.asset.sha256.prefix(16))…")
            guard let issues = entry.issues else {
                lines.append("- 状态：尚未检查")
                lines.append("")
                continue
            }
            if issues.isEmpty {
                lines.append("- 状态：未发现需要提示的项")
                lines.append("")
                continue
            }
            for issue in issues {
                let severity = severityLabel(issue.severity)
                let page = issue.pages.isEmpty ? "" : "（\(issue.pageSummary)）"
                lines.append("- [\(severity)] \(issue.rule.title) · \(issue.title)\(page)")
                if !issue.detail.isEmpty {
                    lines.append("  - 说明：\(issue.detail)")
                }
                if !issue.evidence.isEmpty {
                    lines.append("  - 证据：\(issue.evidence)")
                }
                if issue.rule.needsReview {
                    if let record = confirmation(job: job, assetID: entry.asset.id, rule: issue.rule) {
                        let note = record.note.isEmpty ? "" : "，备注：\(record.note)"
                        lines.append("  - 人工确认：已确认（\(timestamp(record.confirmedAt))\(note)）")
                    } else if issue.severity == .info {
                        lines.append("  - 人工确认：无需处理")
                    } else {
                        lines.append("  - 人工确认：待确认")
                    }
                }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func confirmation(job: Job, assetID: UUID, rule: PreflightRule) -> PreflightConfirmation? {
        job.preflightConfirmations.first { $0.assetID == assetID && $0.rule == rule.rawValue }
    }

    private static func severityLabel(_ severity: PreflightSeverity) -> String {
        switch severity {
        case .error: return "错误"
        case .warning: return "警告"
        case .info: return "通过"
        }
    }

    private static func fmt(_ value: Double) -> String {
        if value.rounded() == value { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }

    private static func timestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
