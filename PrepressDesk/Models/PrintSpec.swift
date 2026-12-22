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
}

enum PreflightFlag: String, Hashable {
    case error, warning, rgb, font, bleed, lowRes
}

enum PreflightSeverity: String, Codable {
    case error     // must fix before output
    case warning   // review recommended
    case info
}

struct PreflightIssue: Identifiable, Equatable {
    let id: UUID
    var severity: PreflightSeverity
    var title: String
    var detail: String

    init(id: UUID = UUID(), severity: PreflightSeverity, title: String, detail: String) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}
