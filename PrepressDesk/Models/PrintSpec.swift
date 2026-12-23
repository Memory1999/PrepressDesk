import Foundation

/// Per-customer press requirements used by the PDF preflight check.
/// Values are advisory: the authoritative numbers come from the print house.
struct PrintSpec: Codable, Equatable {
    var iccName: String = ""
    var tacLimit: Double = 300      // total area coverage, percent
    var bleedMM: Double = 3         // required bleed on each side
    var minFontPT: Double = 6       // smallest allowed font size
    var note: String = ""

    static let `default` = PrintSpec()

    var tacLimitClamped: Double {
        min(400, max(100, tacLimit))
    }

    var bleedMMClamped: Double {
        min(20, max(0, bleedMM))
    }

    /// 影响预检结论的规范字段指纹。备注不参与；数值统一取整到 0.01，
    /// 避免浮点尾差让同一份规范生成不同的缓存键。
    var preflightFingerprint: String {
        let tac = Int((tacLimitClamped * 100).rounded())
        let bleed = Int((bleedMMClamped * 100).rounded())
        let minFont = Int((min(200, max(1, minFontPT)) * 100).rounded())
        let icc = iccName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "icc=\(icc);tac=\(tac);bleed=\(bleed);minFont=\(minFont)"
    }
}

/// Which advisory checks the user wants to run on PDFs. Persisted in LibraryStore.
struct PreflightChecks: Codable, Equatable {
    var rgb = true
    var fonts = true
    var bleed = true
    var lowRes = true
    var authoring = true

    init(rgb: Bool = true, fonts: Bool = true, bleed: Bool = true, lowRes: Bool = true, authoring: Bool = true) {
        self.rgb = rgb
        self.fonts = fonts
        self.bleed = bleed
        self.lowRes = lowRes
        self.authoring = authoring
    }

    static let all = PreflightChecks()
    static let none = PreflightChecks(rgb: false, fonts: false, bleed: false, lowRes: false, authoring: false)

    var selectedCount: Int {
        [rgb, fonts, bleed, lowRes, authoring].filter { $0 }.count
    }

    /// 检查项集合指纹，与 PrintSpec 指纹一起组成预检缓存键。
    var fingerprint: String {
        [rgb, fonts, bleed, lowRes, authoring].map { $0 ? "1" : "0" }.joined()
    }

    var selectedRules: [PreflightRule] {
        var rules: [PreflightRule] = []
        if rgb { rules.append(.rgb) }
        if fonts { rules.append(.fonts) }
        if bleed { rules.append(.bleed) }
        if lowRes { rules.append(.lowRes) }
        if authoring { rules.append(.authoring) }
        return rules
    }
}

enum PreflightFlag: String, Hashable {
    case error, warning, rgb, font, bleed, lowRes
}

enum PreflightSeverity: String, Codable {
    case error     // must fix before output
    case warning   // review recommended
    case info
}

/// Stable rule identifier for one preflight finding. Used for per-item checklist
/// rows, manual confirmations persisted in job.json, and report export.
enum PreflightRule: String, Codable, CaseIterable {
    case rgb
    case fonts
    case bleed
    case lowRes
    case authoring
    case parse
    case empty
    case noChecks
    case passed

    var title: String {
        switch self {
        case .rgb: return "RGB 颜色"
        case .fonts: return "字体嵌入"
        case .bleed: return "出血"
        case .lowRes: return "图片分辨率"
        case .authoring: return "制作软件"
        case .parse: return "PDF 解析"
        case .empty: return "空 PDF"
        case .noChecks: return "检查项"
        case .passed: return "基础预检"
        }
    }

    /// True for findings that require a human decision before finishing the job.
    var needsReview: Bool {
        switch self {
        case .rgb, .fonts, .bleed, .lowRes:
            return true
        case .authoring, .parse, .empty, .noChecks, .passed:
            return false
        }
    }
}

struct PreflightIssue: Identifiable, Equatable, Codable {
    let id: UUID
    var severity: PreflightSeverity
    var title: String
    var detail: String
    /// Which rule produced this finding.
    var rule: PreflightRule
    /// 1-based pages the finding applies to; empty when the finding is file-level.
    var pages: [Int]
    /// Concrete evidence shown in the checklist and exported report.
    var evidence: String

    init(
        id: UUID = UUID(),
        severity: PreflightSeverity,
        title: String,
        detail: String,
        rule: PreflightRule = .passed,
        pages: [Int] = [],
        evidence: String = ""
    ) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.rule = rule
        self.pages = pages
        self.evidence = evidence
    }

    var pageSummary: String {
        guard !pages.isEmpty else { return "" }
        let shown = pages.prefix(12).map(String.init).joined(separator: "、")
        let suffix = pages.count > 12 ? " 等 \(pages.count) 页" : " 页"
        return "第 \(shown)\(suffix)"
    }
}
