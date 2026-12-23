import Foundation

// MARK: - 接入 API
//
// 最终 API：
//
//     let result = IntakeClassifier.classify(
//         fileURL: file.sourceURL,        // 可传 nil；只有 DXF 会尝试读取它
//         fileName: file.relativePath,    // 相对路径或纯文件名都可以，扩展名与关键词都从它读取
//         rules: store.slotRules
//     )
//     file.slot = result.slot
//
// 审核界面可直接使用：
//     result.reason          简体中文理由
//     result.confidence.title 高 / 中 / 低
//     result.isContentBased  是否由解析出的内容证据得出结论（而不是只凭扩展名或文件名）
//     result.dxfSummary      DXF 内容摘要；非 DXF 或解析失败时为 nil
//
// classify 是同步、无状态的纯函数：不读 LibraryStore、不写盘、没有共享缓存。
// 判断顺序：DXF/DWG → PDF/AI 的来稿保护 → 其他文件的 SlotRules → 默认来稿。

// MARK: - 结果模型

/// 内容分类的置信度，title 可直接展示在审核界面。
enum IntakeConfidence: String, Codable, CaseIterable, Equatable {
    case high
    case medium
    case low

    /// 简体中文展示文字。
    var title: String {
        switch self {
        case .high: return "高"
        case .medium: return "中"
        case .low: return "低"
        }
    }
}

/// 图形范围（仅按顶点、圆心/半径粗算，不求解圆弧极值），用于刀线栏目只读预览摘要。
struct IntakeDXFBounds: Equatable {
    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double

    var width: Double { maxX - minX }
    var height: Double { maxY - minY }
}

/// ASCII DXF 成功按组码解析后的内容证据。
struct IntakeDXFSummary: Equatable {
    /// 实体引用到的图层名（已解码、去重并排序）。
    let layerNames: [String]
    /// 命中刀线关键词的图层名。
    let dieLineLayers: [String]
    /// 各实体类型的数量。POLYLINE 内的 VERTEX、SEQEND 等结构记录不单独计数。
    let entityCounts: [String: Int]
    /// 封闭轮廓数量：闭合的多段线、闭合样条、圆和完整椭圆都计入。
    let closedContourCount: Int
    /// LINE、LWPOLYLINE、POLYLINE、SPLINE、CIRCLE、ARC、ELLIPSE 的总数。
    let geometricEntityCount: Int
    /// 几何实体的大致包围盒；没有可计算坐标时为 nil。
    let bounds: IntakeDXFBounds?
    /// `$INSUNITS` 对应的中文单位名；未声明或无法识别时为 nil。
    let unitLabel: String?

    /// 所有记录到的实体总量（包含 TEXT、INSERT 等非几何实体）。
    var entityCount: Int {
        entityCounts.values.reduce(0, +)
    }

    /// 例如「120 × 80 毫米」；未声明单位时用「图形单位」。
    var sizeSummary: String? {
        guard let bounds else { return nil }
        let unit = unitLabel ?? "图形单位"
        return "\(Self.format(bounds.width)) × \(Self.format(bounds.height)) \(unit)"
    }

    private static func format(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded.rounded() == rounded { return "\(Int(rounded))" }
        return String(format: "%.2f", rounded)
    }
}

/// `classify` 的返回值。字段全部为值类型，可由调用方安全地存进审核条目。
struct IntakeClassification: Equatable {
    let slot: Slot
    /// 面向用户的中文理由。
    let reason: String
    /// 置信度；界面可显示 `confidence.title`。
    let confidence: IntakeConfidence
    /// true 表示结论有解析出的内容证据支持；仅凭扩展名或文件名时为 false。
    let isContentBased: Bool
    /// ASCII DXF 解析成功时的摘要；非 DXF 或解析失败时为 nil。
    let dxfSummary: IntakeDXFSummary?

    /// 与 `confidence.title` 等价的便捷展示属性。
    var confidenceTitle: String { confidence.title }
}

// MARK: - 分类器

enum IntakeClassifier {

    /// 根据文件名、SlotRules，以及（仅 DXF）文件内容给出建议栏目。
    ///
    /// - Parameters:
    ///   - fileURL: 实际文件地址；为 nil、不可读或不是 ASCII DXF 时仍按扩展名归为刀线。
    ///   - fileName: 用于扩展名和文件名规则的相对路径或文件名。
    ///   - rules: 用户在设置中维护的栏目关键词。
    static func classify(fileURL: URL?, fileName: String, rules: SlotRules) -> IntakeClassification {
        let name = effectiveFileName(fileName, fileURL: fileURL)
        let ext = normalizedExtension(fileName: name, fileURL: fileURL)

        switch ext {
        case "dxf":
            return classifyDXF(fileURL: fileURL, rules: rules)
        case "dwg":
            return IntakeClassification(
                slot: .dieLine,
                reason: "DWG 是二进制 CAD 图纸格式，未解析内容；按 .dwg 扩展名归为刀线。",
                confidence: .medium,
                isContentBased: false,
                dxfSummary: nil
            )
        case "pdf", "ai":
            return classifyArtwork(fileName: name, ext: ext, rules: rules)
        default:
            return classifyByRules(fileName: name, rules: rules)
        }
    }

    /// PDF/AI：无刀线关键词时直接来稿，避免「印刷」「输出」等规则把版面文件送走。
    /// 有刀线关键词（内置刀线词或用户 rules.dieLine 中的词）时仍归刀线。
    private static func classifyArtwork(fileName: String, ext: String, rules: SlotRules) -> IntakeClassification {
        if let hit = firstMatchingKeyword(in: fileName, keywords: mergedDieLineKeywords(rules: rules)) {
            return IntakeClassification(
                slot: .dieLine,
                reason: "文件名含刀线关键词「\(hit)」，虽然扩展名是 .\(ext)，仍归为刀线。",
                confidence: .medium,
                isContentBased: false,
                dxfSummary: nil
            )
        }
        return IntakeClassification(
            slot: .incoming,
            reason: "PDF/AI 是版面来稿格式，文件名未命中刀线关键词，默认归为来稿；不按印刷、输出等文件名规则分走。",
            confidence: .medium,
            isContentBased: false,
            dxfSummary: nil
        )
    }

    /// 其他扩展名：只按 SlotRules 中配置的关键词判断，最后默认来稿。
    /// 栏目优先级沿用现有规则：刀线 → 工艺 → 输出 → 工单。
    private static func classifyByRules(fileName: String, rules: SlotRules) -> IntakeClassification {
        let groups: [(Slot, [String])] = [
            (.dieLine, rules.dieLine),
            (.process, rules.process),
            (.output, rules.output),
            (.workOrder, rules.workOrder)
        ]

        for (slot, keywords) in groups {
            if let hit = firstMatchingKeyword(in: fileName, keywords: keywords) {
                return IntakeClassification(
                    slot: slot,
                    reason: "文件名含「\(hit)」，命中「\(slot.title)」栏目规则，归为\(slot.title)。",
                    confidence: .medium,
                    isContentBased: false,
                    dxfSummary: nil
                )
            }
        }

        return IntakeClassification(
            slot: .incoming,
            reason: "文件名未命中任何栏目规则，默认归为来稿。",
            confidence: .low,
            isContentBased: false,
            dxfSummary: nil
        )
    }

    // MARK: DXF

    /// 单个 DXF 最多读取 64 MB；超过时直接走扩展名兜底，避免扫描大文件卡住导入界面。
    private static let dxfReadLimitBytes = 64 * 1024 * 1024

    private static func classifyDXF(fileURL: URL?, rules: SlotRules) -> IntakeClassification {
        let keywords = mergedDieLineKeywords(rules: rules)

        guard let fileURL else {
            return dxfExtensionFallback(
                "未提供 DXF 文件地址，未读取内容",
                confidence: .low
            )
        }

        let data: Data
        do {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == false {
                return dxfExtensionFallback(
                    "DXF 路径不是普通文件，未读取内容",
                    confidence: .low
                )
            }
            if let size = values.fileSize, size > dxfReadLimitBytes {
                return dxfExtensionFallback(
                    "DXF 文件超过 \(dxfReadLimitBytes / 1_048_576) MB，未解析内容",
                    confidence: .medium
                )
            }
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            return dxfExtensionFallback(
                "DXF 文件读取失败（文件不存在或无法访问），未解析内容",
                confidence: .low
            )
        }

        guard !data.isEmpty else {
            return dxfExtensionFallback(
                "DXF 文件为空，未解析到内容",
                confidence: .low
            )
        }

        guard !isBinaryDXF(data) else {
            return dxfExtensionFallback(
                "DXF 是二进制格式，当前仅解析 ASCII 文本",
                confidence: .medium
            )
        }

        guard let text = decodeDXFText(data) else {
            return dxfExtensionFallback(
                "DXF 文本解码失败，未解析内容",
                confidence: .low
            )
        }

        let groups = dxfGroups(from: text)
        guard !groups.isEmpty else {
            return dxfExtensionFallback(
                "DXF 内容不是有效的 ASCII 组码文本，未解析到实体",
                confidence: .low
            )
        }

        guard let records = dxfEntityRecords(from: groups) else {
            return dxfExtensionFallback(
                "DXF 中未找到 ENTITIES 段，未解析到实体",
                confidence: .low
            )
        }

        let unitLabel = dxfUnitLabel(from: groups)
        let summary = summarizeDXF(records: records, keywords: keywords, unitLabel: unitLabel)
        let dieLayerCount = summary.dieLineLayers.count
        let closed = summary.closedContourCount
        let geometry = summary.geometricEntityCount

        guard geometry > 0 else {
            let detail = records.isEmpty
                ? "DXF 文本可解析，但 ENTITIES 段没有实体，未找到几何实体"
                : "DXF 文本可解析，但未找到几何实体"
            return IntakeClassification(
                slot: .dieLine,
                reason: "\(detail)；按 .dxf 扩展名归为刀线。",
                confidence: .low,
                isContentBased: false,
                dxfSummary: summary
            )
        }

        let breakdown = entityBreakdown(summary.entityCounts)

        if dieLayerCount > 0 && closed > 0 {
            let layers = summary.dieLineLayers.joined(separator: "、")
            return IntakeClassification(
                slot: .dieLine,
                reason: "DXF 检测到 \(dieLayerCount) 个刀线图层、\(closed) 条封闭轮廓（刀线图层：\(layers)；实体：\(breakdown)）。",
                confidence: .high,
                isContentBased: true,
                dxfSummary: summary
            )
        }

        if dieLayerCount > 0 {
            let layers = summary.dieLineLayers.joined(separator: "、")
            return IntakeClassification(
                slot: .dieLine,
                reason: "DXF 检测到 \(dieLayerCount) 个刀线图层（\(layers)），但未发现封闭轮廓（实体：\(breakdown)）；结合 .dxf 扩展名归为刀线。",
                confidence: .medium,
                isContentBased: true,
                dxfSummary: summary
            )
        }

        if closed > 0 {
            return IntakeClassification(
                slot: .dieLine,
                reason: "DXF 检测到 \(closed) 条封闭轮廓（实体：\(breakdown)），但未发现刀线图层名；结合 .dxf 扩展名归为刀线。",
                confidence: .medium,
                isContentBased: true,
                dxfSummary: summary
            )
        }

        return IntakeClassification(
            slot: .dieLine,
            reason: "DXF 解析到 \(geometry) 条几何实体（\(breakdown)），但未发现刀线图层或封闭轮廓；按 .dxf 扩展名归为刀线。",
            confidence: .medium,
            isContentBased: false,
            dxfSummary: summary
        )
    }

    /// DXF 无法读取或无法解析时的兜底：仍归刀线，并在中文理由里明确是扩展名判断。
    private static func dxfExtensionFallback(_ detail: String, confidence: IntakeConfidence) -> IntakeClassification {
        IntakeClassification(
            slot: .dieLine,
            reason: "\(detail)；按 .dxf 扩展名归为刀线。",
            confidence: confidence,
            isContentBased: false,
            dxfSummary: nil
        )
    }

    private static func isBinaryDXF(_ data: Data) -> Bool {
        if data.starts(with: Array("AutoCAD Binary DXF".utf8)) { return true }
        return data.contains(0)
    }

    /// 先 UTF-8，再兼容旧版中文 Windows 代码页的 GB18030，最后用 ISO Latin-1 兜底；
    /// ASCII 文件永远会走第一条。GB18030 的 NSStringEncoding 原始值与 Foundation 的桥接一致。
    private static func decodeDXFText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) {
            return removingBOM(text)
        }
        let gb18030 = String.Encoding(rawValue: 0x80000632)
        if let text = String(data: data, encoding: gb18030) {
            return removingBOM(text)
        }
        if let text = String(data: data, encoding: .isoLatin1) {
            return removingBOM(text)
        }
        return nil
    }

    private static func removingBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    /// 把 DXF 的「组码行 + 值行」按两行一对拆开；遇到空行或异常行时向后寻找组码行。
    private static func dxfGroups(from text: String) -> [IntakeDXFGroup] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var groups: [IntakeDXFGroup] = []
        var index = 0
        while index + 1 < lines.count {
            let codeLine = lines[index].trimmingCharacters(in: .whitespaces)
            if let code = Int(codeLine) {
                let value = lines[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                groups.append(IntakeDXFGroup(code: code, value: value))
                index += 2
            } else {
                index += 1
            }
        }
        return groups
    }

    /// 只取 ENTITIES 段的记录，避免把 TABLES / BLOCKS / OBJECTS 的记录计入；
    /// 返回 nil 表示文件里根本没有 ENTITIES 段。
    private static func dxfEntityRecords(from groups: [IntakeDXFGroup]) -> [IntakeDXFRecord]? {
        var records: [IntakeDXFRecord] = []
        var inEntities = false
        var awaitingSectionName = false
        var sawEntitiesSection = false
        var currentType: String?
        var currentGroups: [IntakeDXFGroup] = []

        func flushCurrentRecord() {
            guard let type = currentType else { return }
            records.append(IntakeDXFRecord(type: type, groups: currentGroups))
            currentType = nil
            currentGroups = []
        }

        for group in groups {
            let upperValue = group.value.uppercased()

            if group.code == 0 {
                if upperValue == "SECTION" {
                    flushCurrentRecord()
                    inEntities = false
                    awaitingSectionName = true
                    continue
                }
                if upperValue == "ENDSEC" {
                    flushCurrentRecord()
                    inEntities = false
                    awaitingSectionName = false
                    continue
                }
                if upperValue == "EOF" {
                    flushCurrentRecord()
                    break
                }

                awaitingSectionName = false
                if inEntities {
                    flushCurrentRecord()
                    currentType = upperValue
                }
                continue
            }

            if awaitingSectionName && group.code == 2 {
                inEntities = upperValue == "ENTITIES"
                if inEntities { sawEntitiesSection = true }
                awaitingSectionName = false
                continue
            }

            awaitingSectionName = false
            if inEntities, currentType != nil {
                currentGroups.append(group)
            }
        }

        if inEntities {
            flushCurrentRecord()
        }
        return sawEntitiesSection ? records : nil
    }

    /// 读取 HEADER 段的 `$INSUNITS`，映射成常见中文单位名。
    private static func dxfUnitLabel(from groups: [IntakeDXFGroup]) -> String? {
        for index in groups.indices where groups[index].code == 9 {
            guard groups[index].value.uppercased() == "$INSUNITS" else { continue }
            var cursor = index + 1
            while cursor < groups.count, groups[cursor].code != 9 {
                if groups[cursor].code == 70, let raw = Int(groups[cursor].value) {
                    switch raw {
                    case 0: return "未指定单位"
                    case 1: return "英寸"
                    case 2: return "英尺"
                    case 3: return "英里"
                    case 4: return "毫米"
                    case 5: return "厘米"
                    case 6: return "米"
                    case 14: return "分米"
                    default: return "图形单位"
                    }
                }
                cursor += 1
            }
            return nil
        }
        return nil
    }

    private static func summarizeDXF(
        records: [IntakeDXFRecord],
        keywords: [String],
        unitLabel: String?
    ) -> IntakeDXFSummary {
        var entityCounts: [String: Int] = [:]
        var layers: [String] = []
        var seenLayerKeys: Set<String> = []
        var closedContours = 0
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity

        func include(x: Double, y: Double) {
            guard x.isFinite, y.isFinite else { return }
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }

        func include(points: [(x: Double, y: Double)]) {
            for point in points {
                include(x: point.x, y: point.y)
            }
        }

        func includeCircle(centerX: Double?, centerY: Double?, radius: Double?) {
            guard let centerX, let centerY else { return }
            let radius = abs(radius ?? 0)
            include(x: centerX - radius, y: centerY - radius)
            include(x: centerX + radius, y: centerY + radius)
        }

        func addLayer(from record: IntakeDXFRecord) {
            guard let rawLayer = record.firstValue(code: 8) else { return }
            let name = decodeDXFUnicodeEscapes(rawLayer)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let key = name
                .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                .lowercased()
            guard seenLayerKeys.insert(key).inserted else { return }
            layers.append(name)
        }

        var index = 0
        while index < records.count {
            let record = records[index]

            switch record.type {
            case "VERTEX", "SEQEND", "ATTRIB", "ENDBLK":
                // 多段线的顶点等结构记录不是独立实体，由 POLYLINE 分支一起消费。
                index += 1

            default:
                entityCounts[record.type, default: 0] += 1
                addLayer(from: record)

                switch record.type {
                case "LWPOLYLINE":
                    let vertices = dxfPoints(in: record.groups, xCode: 10, yCode: 20)
                    include(points: vertices)
                    let flags = record.firstInt(code: 70) ?? 0
                    let declaredVertices = record.firstInt(code: 90) ?? vertices.count
                    let vertexCount = vertices.isEmpty ? declaredVertices : vertices.count
                    let flagClosed = (flags & 1) != 0
                    if (flagClosed && vertexCount >= 3) || isGeometricallyClosed(vertices) {
                        closedContours += 1
                    }
                    index += 1

                case "POLYLINE":
                    var vertices: [(x: Double, y: Double)] = []
                    var cursor = index + 1
                    while cursor < records.count, records[cursor].type == "VERTEX" {
                        vertices.append(contentsOf: dxfPoints(
                            in: records[cursor].groups,
                            xCode: 10,
                            yCode: 20
                        ))
                        cursor += 1
                    }
                    include(points: vertices)
                    if cursor < records.count, records[cursor].type == "SEQEND" {
                        cursor += 1
                    }
                    let flags = record.firstInt(code: 70) ?? 0
                    if ((flags & 1) != 0 && vertices.count >= 3) || isGeometricallyClosed(vertices) {
                        closedContours += 1
                    }
                    index = cursor

                case "SPLINE":
                    let flags = record.firstInt(code: 70) ?? 0
                    let points = dxfPoints(in: record.groups, xCode: 10, yCode: 20)
                    include(points: points)
                    // 位 1 为闭合，位 2 为周期（也闭合）；再补一个首尾点重合的几何判断。
                    if (flags & 3) != 0 || isGeometricallyClosed(points) {
                        closedContours += 1
                    }
                    index += 1

                case "LINE":
                    let start = dxfPoints(in: record.groups, xCode: 10, yCode: 20)
                    include(points: start)
                    if let x = record.firstDouble(code: 11), let y = record.firstDouble(code: 21) {
                        include(x: x, y: y)
                    }
                    index += 1

                case "POINT":
                    if let x = record.firstDouble(code: 10), let y = record.firstDouble(code: 20) {
                        include(x: x, y: y)
                    }
                    index += 1

                case "CIRCLE":
                    closedContours += 1
                    includeCircle(
                        centerX: record.firstDouble(code: 10),
                        centerY: record.firstDouble(code: 20),
                        radius: record.firstDouble(code: 40)
                    )
                    index += 1

                case "ARC":
                    includeCircle(
                        centerX: record.firstDouble(code: 10),
                        centerY: record.firstDouble(code: 20),
                        radius: record.firstDouble(code: 40)
                    )
                    index += 1

                case "ELLIPSE":
                    if isClosedEllipse(record) {
                        closedContours += 1
                    }
                    if let cx = record.firstDouble(code: 10), let cy = record.firstDouble(code: 20) {
                        include(x: cx, y: cy)
                        if let mx = record.firstDouble(code: 11), let my = record.firstDouble(code: 21) {
                            include(x: cx + mx, y: cy + my)
                            include(x: cx - mx, y: cy - my)
                        }
                    }
                    index += 1

                default:
                    index += 1
                }
            }
        }

        let sortedLayers = layers.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let dieLineLayers = sortedLayers.filter {
            isDieLineLayerName($0, keywords: keywords)
        }
        let geometricCount = entityCounts.reduce(0) { partial, item in
            geometricEntityTypes.contains(item.key) ? partial + item.value : partial
        }

        let bounds: IntakeDXFBounds? = minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
            ? IntakeDXFBounds(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
            : nil

        return IntakeDXFSummary(
            layerNames: sortedLayers,
            dieLineLayers: dieLineLayers,
            entityCounts: entityCounts,
            closedContourCount: closedContours,
            geometricEntityCount: geometricCount,
            bounds: bounds,
            unitLabel: unitLabel
        )
    }

    /// 从组码里按顺序配对 X / Y，得到一条记录里的所有点。
    private static func dxfPoints(
        in groups: [IntakeDXFGroup],
        xCode: Int,
        yCode: Int
    ) -> [(x: Double, y: Double)] {
        var points: [(x: Double, y: Double)] = []
        var pendingX: Double?

        for group in groups {
            if group.code == xCode {
                if let x = Double(group.value) {
                    pendingX = x
                }
            } else if group.code == yCode, let x = pendingX, let y = Double(group.value) {
                points.append((x: x, y: y))
                pendingX = nil
            }
        }
        return points
    }

    /// 有些导出器不置闭合位，但会把首点重复写在末尾；首尾重合且至少有 4 个点也算封闭。
    private static func isGeometricallyClosed(_ points: [(x: Double, y: Double)]) -> Bool {
        guard points.count >= 4, let first = points.first, let last = points.last else {
            return false
        }
        let scale = max(
            1.0,
            max(abs(first.x), max(abs(first.y), max(abs(last.x), abs(last.y))))
        )
        let tolerance = 1e-7 * scale
        return abs(first.x - last.x) <= tolerance && abs(first.y - last.y) <= tolerance
    }

    /// 椭圆起止参数默认是 0 到 2π（整圆）；显式区间接近整圈也算封闭。
    private static func isClosedEllipse(_ record: IntakeDXFRecord) -> Bool {
        let startValue = record.firstDouble(code: 41)
        let endValue = record.firstDouble(code: 42)
        if startValue == nil && endValue == nil { return true }

        let full = 2 * Double.pi
        let start = startValue ?? 0
        let end = endValue ?? full
        let sweep = abs(end - start)
        if sweep <= 1e-12 { return false }
        if abs(sweep - full) <= 1e-6 { return true }
        let remainder = sweep.truncatingRemainder(dividingBy: full)
        return abs(remainder) <= 1e-6 || abs(remainder - full) <= 1e-6
    }

    private static func entityBreakdown(_ counts: [String: Int]) -> String {
        geometricEntityOrder.compactMap { type in
            guard let count = counts[type], count > 0 else { return nil }
            return "\(type) \(count)"
        }.joined(separator: "、")
    }

    // MARK: 关键词与文本匹配

    /// 内置刀线词比 SlotRules 默认值更宽：除刀线、刀模、切线和压线外，
    /// 也覆盖行业中常见的 kiss（吻切）、crease（压痕）等图层名。
    private static let builtInDieLineKeywords: [String] = [
        "刀线", "刀模", "刀模线", "刀版", "模切", "压痕", "压痕线", "压线", "切线", "截线",
        "dieline", "die line", "die-line", "diecut", "die cut", "die-cut", "diecutting", "die",
        "cutcontour", "cut contour", "cut-contour", "cutline", "cut line", "cut-line", "cutting", "cut",
        "kisscut", "kiss cut", "kiss-cut", "kiss",
        "creasing", "creaseline", "crease line", "crease-line", "crease",
        "scoring", "score"
    ]

    private static let geometricEntityOrder = [
        "LWPOLYLINE", "POLYLINE", "LINE", "SPLINE", "CIRCLE", "ARC", "ELLIPSE"
    ]

    private static let geometricEntityTypes = Set(geometricEntityOrder)

    /// 内置词始终生效，再并入用户在 SlotRules.dieLine 里配置的词。
    private static func mergedDieLineKeywords(rules: SlotRules) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in builtInDieLineKeywords + rules.dieLine {
            let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { continue }
            let key = keyword
                .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                .lowercased()
            if seen.insert(key).inserted {
                result.append(keyword)
            }
        }
        return result
    }

    /// 文件名规则沿用 LibraryStore.suggestSlot 的包含匹配（不区分大小写）。
    private static func firstMatchingKeyword(in text: String, keywords: [String]) -> String? {
        for raw in keywords {
            let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { continue }
            if text.range(of: keyword, options: [.caseInsensitive, .widthInsensitive]) != nil {
                return keyword
            }
        }
        return nil
    }

    private static func foldedForMatch(_ text: String) -> String {
        text
            .folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
    }

    /// 图层名的中文词直接包含匹配；英文词按字母边界匹配，
    /// 如 "CUT_LINE" 能命中 cut，而 "AUDIENCE" 不会被误认成包含 die。
    private static func isDieLineLayerName(_ layerName: String, keywords: [String]) -> Bool {
        let foldedLayer = foldedForMatch(layerName)
        for rawKeyword in keywords {
            let keyword = foldedForMatch(rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !keyword.isEmpty else { continue }
            if keyword.unicodeScalars.contains(where: { $0.value > 0x7F }) {
                if foldedLayer.contains(keyword) { return true }
            } else if containsASCIIKeyword(keyword, in: foldedLayer) {
                return true
            }
        }
        return false
    }

    private static func containsASCIIKeyword(_ keyword: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            guard let range = text.range(of: keyword, options: [], range: searchStart..<text.endIndex) else {
                return false
            }

            let beforeIsLetter: Bool
            if range.lowerBound > text.startIndex {
                let previous = text[text.index(before: range.lowerBound)]
                beforeIsLetter = isASCIILetter(previous)
            } else {
                beforeIsLetter = false
            }

            let afterIsLetter: Bool
            if range.upperBound < text.endIndex {
                let next = text[range.upperBound]
                afterIsLetter = isASCIILetter(next)
            } else {
                afterIsLetter = false
            }

            if !beforeIsLetter && !afterIsLetter {
                return true
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, scalar.value < 128 else { return false }
        let value = scalar.value
        return (65...90).contains(value) || (97...122).contains(value)
    }

    /// DXF R12 等旧文件会把中文图层名写成 `\U+5200\U+7EBF`，这里还原成「刀线」。
    private static func decodeDXFUnicodeEscapes(_ raw: String) -> String {
        guard raw.contains("\\U+") || raw.contains("\\u+") else { return raw }
        let characters = Array(raw)
        var output = ""
        var index = 0
        while index < characters.count {
            if index + 7 <= characters.count,
               characters[index] == "\\",
               characters[index + 1] == "U" || characters[index + 1] == "u",
               characters[index + 2] == "+" {
                let hex = String(characters[(index + 3)..<(index + 7)])
                if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                    output.unicodeScalars.append(scalar)
                    index += 7
                    continue
                }
            }
            output.append(characters[index])
            index += 1
        }
        return output
    }

    private static func effectiveFileName(_ fileName: String, fileURL: URL?) -> String {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return fileURL?.lastPathComponent ?? ""
    }

    private static func normalizedExtension(fileName: String, fileURL: URL?) -> String {
        let fromName = (fileName as NSString).pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !fromName.isEmpty { return fromName }
        return (fileURL?.pathExtension ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}

// MARK: - 私有 DXF 解析结构

private struct IntakeDXFGroup {
    let code: Int
    let value: String
}

private struct IntakeDXFRecord {
    let type: String
    let groups: [IntakeDXFGroup]

    func firstValue(code: Int) -> String? {
        groups.first(where: { $0.code == code })?.value
    }

    func firstInt(code: Int) -> Int? {
        guard let raw = firstValue(code: code) else { return nil }
        if let value = Int(raw) { return value }
        if let value = Double(raw) { return Int(value) }
        return nil
    }

    func firstDouble(code: Int) -> Double? {
        guard let raw = firstValue(code: code) else { return nil }
        return Double(raw)
    }
}
