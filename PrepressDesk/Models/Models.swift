import Foundation

enum Slot: String, Codable, CaseIterable, Identifiable, Hashable {
    case incoming, workOrder, dieLine, process, output

    var id: String { rawValue }

    var folderName: String {
        switch self {
        case .incoming: return "来稿"
        case .workOrder: return "工单"
        case .dieLine: return "刀线"
        case .process: return "工艺"
        case .output: return "输出"
        }
    }

    var title: String { folderName }
}

enum Gap: String, CaseIterable, Identifiable, Hashable {
    case incoming, dieLine, process, output

    var id: String { rawValue }

    var title: String {
        switch self {
        case .incoming: return "缺来稿"
        case .dieLine: return "缺刀线"
        case .process: return "缺工艺"
        case .output: return "缺输出"
        }
    }
}

enum JobDefaults {
    static let customer = "麦克韦尔"
}

struct SlotRules: Codable, Equatable {
    var dieLine: [String]
    var process: [String]
    var output: [String]
    var workOrder: [String]

    static let `default` = SlotRules(
        dieLine: ["刀线", "刀模", "die", "cut"],
        process: ["工艺"],
        output: ["输出", "印刷"],
        workOrder: ["工单"]
    )
}

struct JobLink: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var urlString: String
    var note: String
}

/// Printing process plan: the paper/stock to use and the post-press finishing steps.
/// Replaces dropping files into the old 工艺 slot; files can still live on disk but
/// the slot's meaning in the UI is now this structured plan.
struct FinishingGroup: Identifiable, Hashable, Codable {
    var id: String { name }
    let name: String
    let options: [String]
}

/// 盒型下一个子规格（如小盒/中盒/天盒/地盒）对应的用纸。
struct PaperItem: Codable, Equatable, Identifiable, Hashable {
    var id: String { style }
    var style: String
    var paper: String

    init(style: String, paper: String = "") {
        self.style = style
        self.paper = paper
    }
}

struct ProcessPlan: Codable, Equatable {
    /// ① 盒型（先选盒型，再选子规格，再选该规格的用纸）
    var boxType: String = ""
    /// 旧的单用纸字段（保留兼容；新数据用 paperItems）
    var paper: String = ""
    /// ② 子规格 → 用纸（每个子规格一行独立选纸）
    var paperItems: [PaperItem] = []
    /// ③ 印刷后工序（多选，扁平存储，UI 按组展示）
    var finishing: [String] = []
    /// ③-2 按子规格单独指定的后工序，例如 小盒 → ["光膜"]、中盒 → []。
    /// 空数组表示明确"不做"，与未设置（字典里没有 key）含义不同。
    var finishingByStyle: [String: [String]] = [:]
    var note: String = ""

    init(
        boxType: String = "", paper: String = "", paperItems: [PaperItem] = [],
        finishing: [String] = [], finishingByStyle: [String: [String]] = [:], note: String = ""
    ) {
        self.boxType = boxType
        self.paper = paper
        self.paperItems = paperItems
        self.finishing = finishing
        self.finishingByStyle = finishingByStyle
        self.note = note
    }

    /// 盒型 → 常见子规格。用户可再自定义新增。
    static let boxStyles: [String: [String]] = [
        "彩盒": ["小盒", "中盒", "大盒", "天盒", "地盒"],
        "天地盒": ["天盒", "地盒", "内盒"],
        "飞机盒": ["盒身", "盒盖"],
        "书型盒": ["盒身", "书脊", "内页"],
        "磁吸盒": ["盒身", "盒盖", "内托"],
        "手提袋": ["袋身", "袋底"],
        "卡盒": ["小盒", "中盒"],
        "展示盒": ["盒身", "内衬"]
    ]

    static func styles(for boxType: String) -> [String] {
        boxStyles[boxType] ?? []
    }

    /// 盒型选项
    static let boxTypes: [String] = [
        "彩盒", "天地盒", "飞机盒", "书型盒", "磁吸盒", "手提袋", "卡盒", "展示盒"
    ]

    /// 纯用纸 / 面纸选项（已把盒型移出）
    static let paperOptions: [String] = [
        "250G单铜", "300G单铜", "350G单铜", "400G单铜",
        "325G镭射银", "300G镭射金", "300G白卡", "350G白卡", "400G白卡",
        "灰底白板", "白底白板", "金银卡纸", "PET银卡",
        "E瓦", "F瓦", "B瓦", "三层瓦楞", "五瓦楞", "触感纸", "大地纸"
    ]

    /// 后工序按类别分组，覆膜展开即有光膜/哑膜/触感膜，无需在一长串里找。
    static let finishingGroups: [FinishingGroup] = [
        FinishingGroup(name: "覆膜", options: ["光膜", "哑膜", "触感膜", "抗刮膜", "PET膜"]),
        FinishingGroup(name: "UV / 上光", options: ["满版UV", "局部UV", "上光油", "过哑油", "逆向上光"]),
        FinishingGroup(name: "烫印", options: ["烫金", "烫银", "烫红金", "烫镭射"]),
        FinishingGroup(name: "击凸压纹", options: ["击凸", "压凹", "压纹", "磨砂"]),
        FinishingGroup(name: "模切成型", options: ["模切", "压痕", "糊盒", "粘盒"]),
        FinishingGroup(name: "配件工艺", options: ["穿绳", "打孔", "装磁铁", "EVA内衬"]),
        FinishingGroup(name: "印刷 / 裱纸", options: ["专色印刷", "撒粉", "裱纸", "对裱"])
    ]

    /// 扁平列表（兼容旧调用与存储）
    static var finishingOptions: [String] {
        finishingGroups.flatMap { $0.options }
    }

    /// 展示用名称：组内子项带上组名前缀，如「覆膜·哑膜」，避免与其它组重名。
    static func displayName(for option: String) -> String {
        for group in finishingGroups where group.options.contains(option) {
            return "\(group.name)·\(option)"
        }
        return option
    }

    /// 旧字段迁移：paper 里存过盒型名或单用纸；后工序存过带括号的旧名。
    mutating func migrateLegacy() {
        if boxType.isEmpty, Self.boxTypes.contains(paper) {
            boxType = paper
            paper = ""
        }
        // 旧的单用纸字段转成一条"通用"子规格，保留历史选纸。
        if !paper.isEmpty, paperItems.isEmpty {
            paperItems = [PaperItem(style: "通用", paper: paper)]
        }
        paper = ""
        let legacyMap: [String: String] = [
            "覆膜（光膜）": "光膜", "覆膜（哑膜）": "哑膜",
            "UV（满版）": "满版UV", "UV（局部）": "局部UV"
        ]
        finishing = finishing.map { legacyMap[$0] ?? $0 }
    }

    /// Tolerant decode: older job.json files may lack boxType (or the whole plan).
    /// A strict synthesized decoder throws "data couldn't be read" for such files.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boxType = try c.decodeIfPresent(String.self, forKey: .boxType) ?? ""
        paper = try c.decodeIfPresent(String.self, forKey: .paper) ?? ""
        paperItems = try c.decodeIfPresent([PaperItem].self, forKey: .paperItems) ?? []
        finishing = try c.decodeIfPresent([String].self, forKey: .finishing) ?? []
        finishingByStyle = try c.decodeIfPresent([String: [String]].self, forKey: .finishingByStyle) ?? [:]
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        migrateLegacy()
    }

    private enum CodingKeys: String, CodingKey {
        case boxType, paper, paperItems, finishing, finishingByStyle, note
    }

    var isEmpty: Bool {
        boxType.isEmpty && paper.isEmpty && paperItems.isEmpty && finishing.isEmpty
            && finishingByStyle.values.allSatisfy { $0.isEmpty } && note.isEmpty
    }

    /// Count used by the 工艺 slot status. Includes per-style paper, not only the old paper field.
    var filledCount: Int {
        var count = 0
        if !boxType.isEmpty { count += 1 }
        if !paper.isEmpty { count += 1 }
        count += paperItems.filter { !$0.paper.isEmpty }.count
        count += finishing.count
        count += finishingByStyle.values.reduce(0) { $0 + $1.count }
        if !note.isEmpty { count += 1 }
        return count
    }

    /// 工艺总结的一行：例如「小盒+350G单铜+哑膜+局部UV+击凸」。
    /// 每个子规格一行；未设置子规格时只有一行通用总结。
    struct SummaryLine: Identifiable, Equatable {
        let id: String
        /// 行首名称：子规格行是规格名，通用行是盒型（可为空）。
        let heading: String
        /// 子规格名；通用行为空字符串。
        let style: String
        let paper: String
        let finishing: [String]

        var tokens: [String] {
            ([heading, paper] + finishing).filter { !$0.isEmpty }
        }

        var text: String {
            tokens.joined(separator: "+")
        }
    }

    var summaryLines: [SummaryLine] {
        var names: [String] = []
        for item in paperItems where !item.style.isEmpty && item.style != "通用" {
            if !names.contains(item.style) { names.append(item.style) }
        }
        for key in finishingByStyle.keys.sorted() where !key.isEmpty && key != "通用" {
            if !names.contains(key) { names.append(key) }
        }
        let universalPaper = paperItems.first(where: { $0.style == "通用" })?.paper ?? paper
        if names.isEmpty {
            return [SummaryLine(
                id: "__universal__", heading: boxType, style: "",
                paper: universalPaper, finishing: finishing
            )]
        }
        return names.map { style in
            let ownPaper = paperItems.first(where: { $0.style == style })?.paper ?? ""
            let effectivePaper = ownPaper.isEmpty ? universalPaper : ownPaper
            let effectiveFinishing = finishingByStyle[style] ?? finishing
            return SummaryLine(
                id: style, heading: style, style: style,
                paper: effectivePaper, finishing: effectiveFinishing
            )
        }
    }

    var searchText: String {
        var parts = [boxType, paper, note]
        parts.append(contentsOf: paperItems.flatMap { [$0.style, $0.paper] })
        parts.append(contentsOf: finishing)
        for (style, options) in finishingByStyle {
            parts.append(style)
            parts.append(contentsOf: options)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// File-name search inside one slot. A miss is when nothing matches, not when everything matches.
enum FileSearchMatch {
    static func matches(_ fileName: String, query: String, typeFilter: String) -> Bool {
        if !query.isEmpty, !fileName.localizedCaseInsensitiveContains(query) { return false }
        if !typeFilter.isEmpty,
           (fileName as NSString).pathExtension.lowercased() != typeFilter { return false }
        return true
    }

    static func noMatches(fileNames: [String], query: String, typeFilter: String) -> Bool {
        let searching = !query.isEmpty || !typeFilter.isEmpty
        guard searching else { return false }
        return !fileNames.contains { matches($0, query: query, typeFilter: typeFilter) }
    }
}

/// One send-back / communication log line. This is newer than the legacy
/// clientSentAt/clientNote fields; old job.json files decode an empty list.
struct CommunicationEntry: Codable, Identifiable, Equatable {
    var id: UUID
    /// "client" or "colleague". Kept as String so old/unknown values stay readable.
    var direction: String
    var note: String
    var createdAt: Date

    enum Direction: String {
        case client, colleague
    }

    init(id: UUID = UUID(), direction: String, note: String, createdAt: Date = Date()) {
        self.id = id
        self.direction = direction
        self.note = note
        self.createdAt = createdAt
    }
}

struct JobAsset: Codable, Identifiable, Equatable {
    var id: UUID
    var slot: Slot
    var fileName: String
    var sha256: String
    var byteCount: Int64
    var addedAt: Date
    var isDuplicate: Bool
    var duplicateOfJobID: UUID?
    var duplicateOfAssetID: UUID?
    /// Disk modification time captured when the asset was last hashed. When Finder
    /// replaces a same-named file, resync compares this and byteCount to decide
    /// whether the hash and preflight cache must be recomputed.
    var fileModifiedAt: Date?
}

/// One manual confirmation on a preflight checklist row, persisted with the job.
struct PreflightConfirmation: Codable, Identifiable, Equatable {
    var id: UUID
    var assetID: UUID
    var rule: String
    var note: String
    var confirmedAt: Date

    init(id: UUID = UUID(), assetID: UUID, rule: String, note: String = "", confirmedAt: Date = Date()) {
        self.id = id
        self.assetID = assetID
        self.rule = rule
        self.note = note
        self.confirmedAt = confirmedAt
    }
}

/// Client review status for the exported review pack (本地回传闭环，不自建服务端).
enum ClientReviewStatus: String, Codable, CaseIterable {
    case none
    case sent
    case approved
    case changesRequested

    var title: String {
        switch self {
        case .none: return "未发送"
        case .sent: return "已发客户待确认"
        case .approved: return "客户已确认"
        case .changesRequested: return "客户要求修改"
        }
    }
}

struct Job: Codable, Identifiable, Equatable {
    var id: UUID
    var customer: String
    var orderNumber: String
    var title: String
    var dueDate: Date?
    var createdAt: Date
    var note: String
    /// Piece count. Empty when the job.json predates this field.
    var quantity: String
    /// Stock or material. Empty when the job.json predates this field.
    var material: String
    /// Rush. Missing keys in older job.json decode as false.
    var isRush: Bool
    var relativePath: String
    var waiveDieLine: Bool
    var waiveProcess: Bool
    /// Older libraries still store these. They are not shown and are not gaps.
    var clientSentAt: Date?
    var clientNote: String
    var colleagueSentAt: Date?
    var colleagueNote: String
    var links: [JobLink]
    var assets: [JobAsset]
    /// Multiple send-back records. Legacy single fields above remain for compatibility.
    var communications: [CommunicationEntry]
    /// Structured paper + post-press plan for the 工艺 branch.
    var processPlan: ProcessPlan
    /// Last edit time. Falls back to createdAt for older job.json files.
    var modifiedAt: Date
    /// Manual ordering hint; lower sorts first when sort mode is manual.
    var manualOrder: Int
    /// Nil when the user has not marked the job done, including job.json files that predate this field.
    var completedAt: Date?
    /// Manual preflight checklist confirmations (assetID + rule).
    var preflightConfirmations: [PreflightConfirmation]
    /// Client review status: none / sent / approved / changesRequested.
    var clientReviewStatus: ClientReviewStatus
    var clientReviewUpdatedAt: Date?
    var clientReviewNote: String

    init(
        id: UUID,
        customer: String,
        orderNumber: String,
        title: String,
        dueDate: Date?,
        createdAt: Date,
        note: String,
        quantity: String = "",
        material: String = "",
        isRush: Bool = false,
        relativePath: String,
        waiveDieLine: Bool,
        waiveProcess: Bool,
        clientSentAt: Date?,
        clientNote: String,
        colleagueSentAt: Date?,
        colleagueNote: String,
        links: [JobLink],
        assets: [JobAsset],
        communications: [CommunicationEntry] = [],
        processPlan: ProcessPlan = ProcessPlan(),
        modifiedAt: Date? = nil,
        manualOrder: Int = 0,
        completedAt: Date? = nil,
        preflightConfirmations: [PreflightConfirmation] = [],
        clientReviewStatus: ClientReviewStatus = .none,
        clientReviewUpdatedAt: Date? = nil,
        clientReviewNote: String = ""
    ) {
        self.id = id
        self.customer = customer
        self.orderNumber = orderNumber
        self.title = title
        self.dueDate = dueDate
        self.createdAt = createdAt
        self.note = note
        self.quantity = quantity
        self.material = material
        self.isRush = isRush
        self.relativePath = relativePath
        self.waiveDieLine = waiveDieLine
        self.waiveProcess = waiveProcess
        self.clientSentAt = clientSentAt
        self.clientNote = clientNote
        self.colleagueSentAt = colleagueSentAt
        self.colleagueNote = colleagueNote
        self.links = links
        self.assets = assets
        self.communications = communications
        self.processPlan = processPlan
        self.modifiedAt = modifiedAt ?? createdAt
        self.manualOrder = manualOrder
        self.completedAt = completedAt
        self.preflightConfirmations = preflightConfirmations
        self.clientReviewStatus = clientReviewStatus
        self.clientReviewUpdatedAt = clientReviewUpdatedAt
        self.clientReviewNote = clientReviewNote
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        customer = try container.decodeIfPresent(String.self, forKey: .customer) ?? ""
        orderNumber = try container.decodeIfPresent(String.self, forKey: .orderNumber) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        dueDate = try container.decodeIfPresent(Date.self, forKey: .dueDate)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        quantity = try container.decodeIfPresent(String.self, forKey: .quantity) ?? ""
        material = try container.decodeIfPresent(String.self, forKey: .material) ?? ""
        isRush = try container.decodeIfPresent(Bool.self, forKey: .isRush) ?? false
        relativePath = try container.decodeIfPresent(String.self, forKey: .relativePath) ?? ""
        waiveDieLine = try container.decodeIfPresent(Bool.self, forKey: .waiveDieLine) ?? false
        waiveProcess = try container.decodeIfPresent(Bool.self, forKey: .waiveProcess) ?? false
        clientSentAt = try container.decodeIfPresent(Date.self, forKey: .clientSentAt)
        clientNote = try container.decodeIfPresent(String.self, forKey: .clientNote) ?? ""
        colleagueSentAt = try container.decodeIfPresent(Date.self, forKey: .colleagueSentAt)
        colleagueNote = try container.decodeIfPresent(String.self, forKey: .colleagueNote) ?? ""
        links = try container.decodeIfPresent([JobLink].self, forKey: .links) ?? []
        assets = try container.decodeIfPresent([JobAsset].self, forKey: .assets) ?? []
        communications = try container.decodeIfPresent([CommunicationEntry].self, forKey: .communications) ?? []
        // One-time migration: old libraries stored a single send-back per side.
        if communications.isEmpty {
            var migrated: [CommunicationEntry] = []
            if let at = clientSentAt, !clientNote.isEmpty {
                migrated.append(CommunicationEntry(direction: "client", note: clientNote, createdAt: at))
            }
            if let at = colleagueSentAt, !colleagueNote.isEmpty {
                migrated.append(CommunicationEntry(direction: "colleague", note: colleagueNote, createdAt: at))
            }
            communications = migrated.sorted { $0.createdAt > $1.createdAt }
        }
        processPlan = try container.decodeIfPresent(ProcessPlan.self, forKey: .processPlan) ?? ProcessPlan()
        processPlan.migrateLegacy()
        modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? createdAt
        manualOrder = try container.decodeIfPresent(Int.self, forKey: .manualOrder) ?? 0
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        preflightConfirmations = try container.decodeIfPresent([PreflightConfirmation].self, forKey: .preflightConfirmations) ?? []
        clientReviewStatus = try container.decodeIfPresent(ClientReviewStatus.self, forKey: .clientReviewStatus) ?? .none
        clientReviewUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .clientReviewUpdatedAt)
        clientReviewNote = try container.decodeIfPresent(String.self, forKey: .clientReviewNote) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(customer, forKey: .customer)
        try container.encode(orderNumber, forKey: .orderNumber)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(dueDate, forKey: .dueDate)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(note, forKey: .note)
        try container.encode(quantity, forKey: .quantity)
        try container.encode(material, forKey: .material)
        try container.encode(isRush, forKey: .isRush)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encode(waiveDieLine, forKey: .waiveDieLine)
        try container.encode(waiveProcess, forKey: .waiveProcess)
        try container.encodeIfPresent(clientSentAt, forKey: .clientSentAt)
        try container.encode(clientNote, forKey: .clientNote)
        try container.encodeIfPresent(colleagueSentAt, forKey: .colleagueSentAt)
        try container.encode(colleagueNote, forKey: .colleagueNote)
        try container.encode(links, forKey: .links)
        try container.encode(assets, forKey: .assets)
        try container.encode(communications, forKey: .communications)
        try container.encode(processPlan, forKey: .processPlan)
        try container.encode(modifiedAt, forKey: .modifiedAt)
        try container.encode(manualOrder, forKey: .manualOrder)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encode(preflightConfirmations, forKey: .preflightConfirmations)
        try container.encode(clientReviewStatus, forKey: .clientReviewStatus)
        try container.encodeIfPresent(clientReviewUpdatedAt, forKey: .clientReviewUpdatedAt)
        try container.encode(clientReviewNote, forKey: .clientReviewNote)
    }

    private enum CodingKeys: String, CodingKey {
        case id, customer, orderNumber, title, dueDate, createdAt, note, relativePath
        case quantity, material, isRush
        case waiveDieLine, waiveProcess
        case clientSentAt, clientNote, colleagueSentAt, colleagueNote
        case links, assets, communications, processPlan, modifiedAt, manualOrder, completedAt
        case preflightConfirmations, clientReviewStatus, clientReviewUpdatedAt, clientReviewNote
    }

    /// File gaps are hints. Work-order files and links are never gaps. Send-back fields are ignored.
    var gaps: [Gap] {
        var result: [Gap] = []
        if !assets.contains(where: { $0.slot == .incoming }) {
            result.append(.incoming)
        }
        if !waiveDieLine && !assets.contains(where: { $0.slot == .dieLine }) {
            result.append(.dieLine)
        }
        // 工艺 is a paper + finishing plan now, not a required file. Old jobs with
        // a process file but no plan are still treated as complete via the file check.
        if !waiveProcess
            && processPlan.isEmpty
            && !assets.contains(where: { $0.slot == .process }) {
            result.append(.process)
        }
        if !assets.contains(where: { $0.slot == .output }) {
            result.append(.output)
        }
        return result
    }
}

extension Job {
    /// 字段级三方合并：本窗口改过的字段以本窗口为准，没改过的字段保留库里最新值，
    /// 避免两个窗口/后台导入/人工确认互相覆盖整份 job.json。
    static func merged(base: Job, mine: Job, theirs: Job) -> Job {
        func pick<T: Equatable>(_ mine: T, _ base: T, _ theirs: T) -> T {
            mine == base ? theirs : mine
        }
        var result = mine
        result.customer = pick(mine.customer, base.customer, theirs.customer)
        result.orderNumber = pick(mine.orderNumber, base.orderNumber, theirs.orderNumber)
        result.title = pick(mine.title, base.title, theirs.title)
        result.dueDate = pick(mine.dueDate, base.dueDate, theirs.dueDate)
        result.note = pick(mine.note, base.note, theirs.note)
        result.quantity = pick(mine.quantity, base.quantity, theirs.quantity)
        result.material = pick(mine.material, base.material, theirs.material)
        result.isRush = pick(mine.isRush, base.isRush, theirs.isRush)
        result.waiveDieLine = pick(mine.waiveDieLine, base.waiveDieLine, theirs.waiveDieLine)
        result.waiveProcess = pick(mine.waiveProcess, base.waiveProcess, theirs.waiveProcess)
        result.links = pick(mine.links, base.links, theirs.links)
        result.assets = pick(mine.assets, base.assets, theirs.assets)
        result.communications = pick(mine.communications, base.communications, theirs.communications)
        result.processPlan = pick(mine.processPlan, base.processPlan, theirs.processPlan)
        result.manualOrder = pick(mine.manualOrder, base.manualOrder, theirs.manualOrder)
        result.completedAt = pick(mine.completedAt, base.completedAt, theirs.completedAt)
        result.preflightConfirmations = pick(mine.preflightConfirmations, base.preflightConfirmations, theirs.preflightConfirmations)
        result.clientReviewStatus = pick(mine.clientReviewStatus, base.clientReviewStatus, theirs.clientReviewStatus)
        result.clientReviewUpdatedAt = pick(mine.clientReviewUpdatedAt, base.clientReviewUpdatedAt, theirs.clientReviewUpdatedAt)
        result.clientReviewNote = pick(mine.clientReviewNote, base.clientReviewNote, theirs.clientReviewNote)
        result.relativePath = theirs.relativePath
        result.modifiedAt = theirs.modifiedAt
        return result
    }

    /// 同一字段在两个窗口里都被改成不同值，返回中文字段名用于提示。
    static func conflictingFields(base: Job, mine: Job, theirs: Job) -> [String] {
        var fields: [String] = []
        func check<T: Equatable>(_ name: String, _ mine: T, _ base: T, _ theirs: T) {
            if mine != base && theirs != base && mine != theirs {
                fields.append(name)
            }
        }
        check("客户", mine.customer, base.customer, theirs.customer)
        check("单号", mine.orderNumber, base.orderNumber, theirs.orderNumber)
        check("标题", mine.title, base.title, theirs.title)
        check("交期", mine.dueDate, base.dueDate, theirs.dueDate)
        check("数量", mine.quantity, base.quantity, theirs.quantity)
        check("材质", mine.material, base.material, theirs.material)
        check("备注", mine.note, base.note, theirs.note)
        return fields
    }
}

enum SidebarTab: String, Codable, Hashable {
    case today, incomplete, alerts, all, customers
}

/// Sort order for the sidebar job lists. `manual` uses Job.manualOrder.
enum JobSortMode: String, Codable, CaseIterable, Identifiable {
    case createdDesc, createdAsc, modifiedDesc, dueDate, manual

    var id: String { rawValue }

    var label: String {
        switch self {
        case .createdDesc: return "创建日期（新→旧）"
        case .createdAsc: return "创建日期（旧→新）"
        case .modifiedDesc: return "修改日期（新→旧）"
        case .dueDate: return "交期"
        case .manual: return "手动排序"
        }
    }
}

/// How a production slot reads in the sidebar dots.
enum SlotFill: Equatable {
    case present, waived, missing
}

extension Job {
    /// Slots shown as the four status dots, in production order.
    static let statusSlots: [Slot] = [.incoming, .dieLine, .process, .output]

    /// Order number and title, for menus and reminders.
    var shortLabel: String {
        [orderNumber, title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    var gapSummary: String {
        gaps.map(\.title).joined(separator: "、")
    }

    /// All four production slots have a file, or 刀线/工艺 is waived, and nobody has marked the job done.
    var canFinish: Bool {
        completedAt == nil && gaps.isEmpty
    }

    func slotFill(_ slot: Slot) -> SlotFill {
        if slot == .process && !processPlan.isEmpty { return .present }
        if assets.contains(where: { $0.slot == slot }) {
            return .present
        }
        switch slot {
        case .dieLine where waiveDieLine: return .waived
        case .process where waiveProcess: return .waived
        default: return .missing
        }
    }

    func branchStatus(for slot: Slot) -> String {
        if slot == .process {
            let fileCount = assets.filter { $0.slot == .process }.count
            var parts: [String] = []
            if !processPlan.isEmpty {
                parts.append("方案已填 \(processPlan.filledCount) 项")
            }
            if fileCount > 0 {
                parts.append("已有 \(fileCount) 个文件")
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
            if slotFill(slot) == .waived { return "不需要" }
            return "还没有"
        }
        let count = assets.filter { $0.slot == slot }.count
        if count > 0 { return "已有 \(count)" }
        if slotFill(slot) == .waived { return "不需要" }
        return "还没有"
    }

    func linkStatus(count: Int) -> String {
        count > 0 ? "已有 \(count)" : "还没有"
    }

    var communicationStatus: String {
        communications.isEmpty ? "还没有" : "已有 \(communications.count)"
    }

    /// Unfinished rush, due today, overdue, or created today. A job finished today
    /// stays on 今天 for that calendar day only, even if it is rush or overdue.
    func belongsInToday(on day: Date, calendar: Calendar = .current) -> Bool {
        if let completedAt {
            return calendar.isDate(completedAt, inSameDayAs: day)
        }
        if isRush { return true }
        if calendar.isDate(createdAt, inSameDayAs: day) { return true }
        guard dueDate != nil else { return false }
        return dueBucket(on: day, calendar: calendar) <= 1
    }

    /// 0 overdue, 1 due today, 2 anything else.
    func dueBucket(on day: Date, calendar: Calendar = .current) -> Int {
        guard let dueDate else { return 2 }
        let dueDay = calendar.startOfDay(for: dueDate)
        let today = calendar.startOfDay(for: day)
        if dueDay < today { return 0 }
        if dueDay == today { return 1 }
        return 2
    }

    /// Rush first, then overdue, then due today, then newest.
    static func queueIsBefore(_ lhs: Job, _ rhs: Job, now: Date, calendar: Calendar = .current) -> Bool {
        if lhs.isRush != rhs.isRush { return lhs.isRush }
        let leftBucket = lhs.dueBucket(on: now, calendar: calendar)
        let rightBucket = rhs.dueBucket(on: now, calendar: calendar)
        if leftBucket != rightBucket { return leftBucket < rightBucket }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
