import Foundation

/// Builds a read-only client review pack (Markdown) from a job snapshot:
/// identity, process plan, file list, preflight conclusions, DXF summaries and
/// communication history. Exported locally; no server round-trip.
enum ReviewPack {
    static func build(
        job: Job,
        spec: PrintSpec,
        checks: PreflightChecks,
        issuesByAsset: [UUID: [PreflightIssue]],
        dxfByAsset: [UUID: IntakeDXFSummary]
    ) -> String {
        var lines: [String] = []
        lines.append("# 审稿包 · \(job.title)")
        lines.append("")
        lines.append("> 本文件为只读审稿摘要，由「印前台」本地导出。请在沟通记录里回填确认或修改意见。")
        lines.append("")
        lines.append("## 工单信息")
        lines.append("")
        lines.append("- 客户：\(job.customer)")
        lines.append("- 单号：\(job.orderNumber.isEmpty ? "—" : job.orderNumber)")
        lines.append("- 标题：\(job.title)")
        lines.append("- 数量：\(job.quantity.isEmpty ? "—" : job.quantity)")
        lines.append("- 材质：\(job.material.isEmpty ? "—" : job.material)")
        lines.append("- 交期：\(dueText(job.dueDate))")
        if !job.note.isEmpty {
            lines.append("- 备注：\(job.note)")
        }
        lines.append("- 审稿状态：\(job.clientReviewStatus.title)")
        if !job.clientReviewNote.isEmpty {
            lines.append("- 审稿备注：\(job.clientReviewNote)")
        }
        lines.append("")

        lines.append("## 工艺方案")
        lines.append("")
        let plan = job.processPlan
        lines.append("- 盒型：\(plan.boxType.isEmpty ? "—" : plan.boxType)")
        let summaryLines = plan.summaryLines.map(\.text).filter { !$0.isEmpty }
        if summaryLines.isEmpty {
            lines.append("- 工艺：—")
        } else {
            for line in summaryLines {
                lines.append("- \(line)")
            }
        }
        if !plan.note.isEmpty {
            lines.append("- 工艺备注：\(plan.note)")
        }
        lines.append("")

        lines.append("## 文件清单")
        lines.append("")
        for slot in Slot.allCases {
            let assets = job.assets.filter { $0.slot == slot }
            lines.append("### \(slot.title)（\(assets.count) 个）")
            lines.append("")
            if assets.isEmpty {
                lines.append("- 无")
            } else {
                for asset in assets {
                    lines.append("- \(asset.fileName) · \(asset.byteCount) 字节 · \(asset.sha256.prefix(12))…")
                }
            }
            lines.append("")
        }

        lines.append("## 预检结论")
        lines.append("")
        lines.append("- 规范：ICC \(spec.iccName.isEmpty ? "未设置" : spec.iccName) · TAC \(Int(spec.tacLimitClamped))% · 出血 \(fmt(spec.bleedMMClamped))mm")
        lines.append("- 检查项：\(checks.selectedRules.map(\.title).joined(separator: "、"))")
        lines.append("")
        let pdfs = job.assets.filter { PDFPreflight.isPDF(fileName: $0.fileName) }
        if pdfs.isEmpty {
            lines.append("- 这张工单还没有 PDF 文件。")
            lines.append("")
        }
        for asset in pdfs {
            lines.append("### \(asset.fileName)")
            lines.append("")
            guard let issues = issuesByAsset[asset.id] else {
                lines.append("- 尚未检查")
                lines.append("")
                continue
            }
            let important = issues.filter { $0.severity != .info }
            if important.isEmpty {
                lines.append("- 未发现需要处理的预检项。")
            } else {
                for issue in important {
                    let page = issue.pages.isEmpty ? "" : "（\(issue.pageSummary)）"
                    lines.append("- [\(severityLabel(issue.severity))] \(issue.rule.title)：\(issue.title)\(page)")
                    if !issue.evidence.isEmpty {
                        lines.append("  - 证据：\(issue.evidence)")
                    }
                    if issue.rule.needsReview {
                        if let record = PreflightReport.confirmation(job: job, assetID: asset.id, rule: issue.rule) {
                            let note = record.note.isEmpty ? "" : "，备注：\(record.note)"
                            lines.append("  - 人工确认：已确认\(note)")
                        } else {
                            lines.append("  - 人工确认：待确认（请客户一起确认是否可接受）")
                        }
                    }
                }
            }
            lines.append("")
        }

        let dxfAssets = job.assets.filter { (($0.fileName as NSString).pathExtension.lowercased()) == "dxf" }
        if !dxfAssets.isEmpty {
            lines.append("## 刀线摘要")
            lines.append("")
            for asset in dxfAssets {
                lines.append("### \(asset.fileName)")
                lines.append("")
                guard let summary = dxfByAsset[asset.id] else {
                    lines.append("- 未解析到摘要")
                    lines.append("")
                    continue
                }
                lines.append("- 尺寸：\(summary.sizeSummary ?? "—")")
                lines.append("- 图层：\(summary.layerNames.isEmpty ? "—" : summary.layerNames.joined(separator: "、"))")
                lines.append("- 刀线图层：\(summary.dieLineLayers.isEmpty ? "未识别" : summary.dieLineLayers.joined(separator: "、"))")
                lines.append("- 封闭轮廓：\(summary.closedContourCount) 条 · 几何实体：\(summary.geometricEntityCount) 个")
                lines.append("")
            }
        }

        lines.append("## 沟通记录")
        lines.append("")
        if job.communications.isEmpty {
            lines.append("- 暂无记录")
        } else {
            for entry in job.communications {
                let who = entry.direction == "client" ? "客户回传" : "同事回传"
                lines.append("- \(timestamp(entry.createdAt)) · \(who)：\(entry.note)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func severityLabel(_ severity: PreflightSeverity) -> String {
        switch severity {
        case .error: return "错误"
        case .warning: return "警告"
        case .info: return "通过"
        }
    }

    private static func dueText(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func fmt(_ value: Double) -> String {
        if value.rounded() == value { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }
}
