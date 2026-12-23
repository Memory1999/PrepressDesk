import Foundation

/// 内容分类的独立自检：只使用 Foundation 和临时目录，不读取用户库，也不依赖 LibraryStore。
///
/// 从现有的 `--self-check` 调用（二选一，只需加一行）：
/// 1. 在 `PrepressDeskApp.performSelfCheck()` 的 `try checker.runSelfCheck()` 之后：
///        try IntakeClassifierSelfCheck.run()
/// 2. 或在 `LibraryStore.runSelfCheck()` 末尾：
///        try IntakeClassifierSelfCheck.run()
///
/// 失败时抛出的错误遵循 LocalizedError，现有 catch 会打印 SELF_CHECK_FAIL 和中文原因。
enum IntakeClassifierSelfCheck {

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent(
            "PrepressDeskIntakeSelfCheck-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let rules = SlotRules.default

        // 1) ASCII DXF 内容证据：2 个刀线图层、4 条封闭轮廓、7 条几何实体。
        //    文件名故意带「印刷」，验证内容识别和扩展名优先于其他栏目规则。
        let sampleDXFURL = try writeText(sampleDXF, named: "印刷版式.dxf", in: root)
        let dxfResult = IntakeClassifier.classify(
            fileURL: sampleDXFURL,
            fileName: sampleDXFURL.lastPathComponent,
            rules: rules
        )
        try expect(dxfResult.slot == .dieLine, "ASCII DXF 应归为刀线")
        try expect(dxfResult.confidence == .high, "同时有刀线图层和封闭轮廓时应为高置信度")
        try expect(dxfResult.isContentBased, "DXF 内容证据应标为内容识别")
        try expect(
            dxfResult.reason.contains("DXF 检测到 2 个刀线图层"),
            "DXF 理由应说明 2 个刀线图层，实际：\(dxfResult.reason)"
        )
        try expect(
            dxfResult.reason.contains("4 条封闭轮廓"),
            "DXF 理由应说明 4 条封闭轮廓，实际：\(dxfResult.reason)"
        )
        guard let summary = dxfResult.dxfSummary else {
            throw Failure(message: "ASCII DXF 解析成功时应有 dxfSummary")
        }
        try expect(
            Set(summary.layerNames) == Set(["刀线", "CUT_LINE", "AUDIENCE", "辅助线"]),
            "应识别实体用到的图层名，实际：\(summary.layerNames)"
        )
        try expect(summary.dieLineLayers.count == 2, "应识别到 2 个刀线图层，实际：\(summary.dieLineLayers)")
        try expect(
            !summary.dieLineLayers.contains("AUDIENCE"),
            "英文图层名应按字母边界匹配，AUDIENCE 不应被当成 die"
        )
        try expect(summary.closedContourCount == 4, "应识别 4 条封闭轮廓，实际：\(summary.closedContourCount)")
        try expect(
            summary.geometricEntityCount == 7,
            "应识别 7 条几何实体，实际：\(summary.geometricEntityCount)"
        )
        try expect(summary.entityCounts["LWPOLYLINE"] == 2, "应识别 2 条 LWPOLYLINE")
        try expect(summary.entityCounts["POLYLINE"] == 1, "应识别 1 条 POLYLINE")
        try expect(summary.entityCounts["LINE"] == 1, "应识别 1 条 LINE")
        try expect(summary.entityCounts["SPLINE"] == 1, "应识别 1 条 SPLINE")
        try expect(summary.entityCounts["CIRCLE"] == 1, "应识别 1 条 CIRCLE")
        try expect(summary.entityCounts["ARC"] == 1, "应识别 1 条 ARC")
        try expect(
            summary.entityCounts["VERTEX"] == nil && summary.entityCounts["SEQEND"] == nil,
            "VERTEX、SEQEND 不应被当作独立实体计数"
        )

        // 2) 解析失败、文件不可读或不存在的 DXF 不崩溃：仍按扩展名归刀线并说明。
        let brokenURL = try writeText("这不是可解析的 DXF 组码文本。", named: "损坏的版面.dxf", in: root)
        let broken = IntakeClassifier.classify(
            fileURL: brokenURL,
            fileName: brokenURL.lastPathComponent,
            rules: rules
        )
        try expect(broken.slot == .dieLine, "无法解析的 DXF 仍应归为刀线")
        try expect(!broken.isContentBased, "解析失败时不应标为内容识别")
        try expect(broken.confidence == .low, "解析失败的 DXF 应为低置信度")
        try expect(
            broken.reason.contains("扩展名") && broken.reason.contains(".dxf"),
            "解析失败理由应明确是扩展名判断，实际：\(broken.reason)"
        )
        try expect(broken.dxfSummary == nil, "解析失败时不应伪造 dxfSummary")

        let missingURL = root.appendingPathComponent("找不到的刀线.dxf")
        let missing = IntakeClassifier.classify(
            fileURL: missingURL,
            fileName: missingURL.lastPathComponent,
            rules: rules
        )
        try expect(missing.slot == .dieLine, "不存在的 DXF 仍应归为刀线")
        try expect(!missing.isContentBased, "不存在的 DXF 不应标为内容识别")
        try expect(
            missing.reason.contains("扩展名"),
            "文件读取失败时理由应说明是扩展名判断，实际：\(missing.reason)"
        )

        let noURL = IntakeClassifier.classify(fileURL: nil, fileName: "没有地址的刀线.dxf", rules: rules)
        try expect(
            noURL.slot == .dieLine && !noURL.isContentBased && noURL.reason.contains("扩展名"),
            "fileURL 为 nil 的 DXF 也应按扩展名兜底"
        )

        let binaryURL = try writeBytes(
            Data("AutoCAD Binary DXF\r\n\u{1a}\0".utf8),
            named: "二进制刀线.dxf",
            in: root
        )
        let binary = IntakeClassifier.classify(
            fileURL: binaryURL,
            fileName: binaryURL.lastPathComponent,
            rules: rules
        )
        try expect(
            binary.slot == .dieLine && !binary.isContentBased && binary.reason.contains("扩展名"),
            "二进制 DXF 不应被当作 ASCII 解析，但应按扩展名归刀线"
        )

        // 3) DWG 不解析内容，按扩展名归刀线。
        let dwgURL = try writeText("AC1032", named: "印刷版式.dwg", in: root)
        let dwg = IntakeClassifier.classify(
            fileURL: dwgURL,
            fileName: dwgURL.lastPathComponent,
            rules: rules
        )
        try expect(dwg.slot == .dieLine, "DWG 应归为刀线")
        try expect(!dwg.isContentBased, "DWG 只按扩展名判断，不应标为内容识别")
        try expect(
            dwg.reason.contains(".dwg") && dwg.reason.contains("扩展名"),
            "DWG 理由应说明扩展名，实际：\(dwg.reason)"
        )
        try expect(dwg.dxfSummary == nil, "DWG 不应带 DXF 摘要")

        // 4) PDF/AI 的来稿保护：没有刀线关键词时，即使含「印刷」「工艺」「输出」也不走输出栏目。
        let pdfURL = try writeText(minimalPDF, named: "印刷工艺输出.pdf", in: root)
        let pdf = IntakeClassifier.classify(fileURL: pdfURL, fileName: pdfURL.lastPathComponent, rules: rules)
        try expect(pdf.slot == .incoming, "无刀线关键词的 PDF 应归为来稿，不能被印刷/输出规则送走")
        try expect(!pdf.isContentBased, "PDF 来稿保护不应标为内容识别")
        try expect(pdf.reason.contains("来稿"), "PDF 来稿理由应说明归为来稿")

        let aiURL = try writeText(minimalAI, named: "客户输出稿.ai", in: root)
        let ai = IntakeClassifier.classify(fileURL: aiURL, fileName: aiURL.lastPathComponent, rules: rules)
        try expect(ai.slot == .incoming, "无刀线关键词的 AI 应归为来稿")
        try expect(!ai.isContentBased, "AI 来稿保护不应标为内容识别")

        // 5) PDF/AI 命中刀线关键词（默认规则、内置压痕词、自定义规则）时仍归刀线。
        let diePDFURL = try writeText(minimalPDF, named: "包装盒刀线.pdf", in: root)
        let diePDF = IntakeClassifier.classify(
            fileURL: diePDFURL,
            fileName: diePDFURL.lastPathComponent,
            rules: rules
        )
        try expect(diePDF.slot == .dieLine, "文件名含「刀线」的 PDF 应归为刀线")
        try expect(!diePDF.isContentBased, "PDF 的刀线判断来自文件名，不应标为内容识别")
        try expect(diePDF.reason.contains("文件名"), "文件名命中的理由应说明文件名")

        let dieAIURL = try writeText(minimalAI, named: "刀模图.ai", in: root)
        let dieAI = IntakeClassifier.classify(
            fileURL: dieAIURL,
            fileName: dieAIURL.lastPathComponent,
            rules: rules
        )
        try expect(dieAI.slot == .dieLine, "文件名含「刀模」的 AI 应归为刀线")

        let creaseURL = try writeText(minimalPDF, named: "压痕示意图.pdf", in: root)
        let crease = IntakeClassifier.classify(
            fileURL: creaseURL,
            fileName: creaseURL.lastPathComponent,
            rules: rules
        )
        try expect(crease.slot == .dieLine, "文件名含内置刀线词「压痕」的 PDF 应归为刀线")

        let customRules = SlotRules(
            dieLine: ["白样"],
            process: ["工艺"],
            output: ["输出", "印刷"],
            workOrder: ["工单"]
        )
        let customPDFURL = try writeText(minimalPDF, named: "白样确认.pdf", in: root)
        let customPDF = IntakeClassifier.classify(
            fileURL: customPDFURL,
            fileName: customPDFURL.lastPathComponent,
            rules: customRules
        )
        try expect(customPDF.slot == .dieLine, "自定义 dieLine 规则命中 PDF 时应归为刀线")
        try expect(customPDF.reason.contains("白样"), "自定义规则的理由应包含命中的关键词")

        // 6) 其他扩展名走 SlotRules，再默认来稿。
        let processURL = try writeText("占位内容", named: "表面工艺说明.txt", in: root)
        let process = IntakeClassifier.classify(
            fileURL: processURL,
            fileName: processURL.lastPathComponent,
            rules: rules
        )
        try expect(process.slot == .process, "文件名含「工艺」应归为工艺")
        try expect(!process.isContentBased && process.confidence == .medium, "文件名规则应为中置信度、非内容识别")

        let outputURL = try writeText("占位内容", named: "印刷输出说明.txt", in: root)
        let output = IntakeClassifier.classify(
            fileURL: outputURL,
            fileName: outputURL.lastPathComponent,
            rules: rules
        )
        try expect(output.slot == .output, "文件名含「输出」应归为输出")

        let workOrderURL = try writeText("占位内容", named: "客户工单.txt", in: root)
        let workOrder = IntakeClassifier.classify(
            fileURL: workOrderURL,
            fileName: workOrderURL.lastPathComponent,
            rules: rules
        )
        try expect(workOrder.slot == .workOrder, "文件名含「工单」应归为工单")

        let plainURL = try writeText("占位内容", named: "随手备注.txt", in: root)
        let plain = IntakeClassifier.classify(
            fileURL: plainURL,
            fileName: plainURL.lastPathComponent,
            rules: rules
        )
        try expect(plain.slot == .incoming, "未命中任何规则的其他文件应默认归为来稿")
        try expect(plain.confidence == .low, "默认来稿应为低置信度")
        try expect(plain.reason.contains("默认归为来稿"), "默认来稿的理由应说明原因")
    }

    /// 自检用最小 ASCII DXF：含 LWPOLYLINE、POLYLINE、LINE、SPLINE、CIRCLE、ARC，
    /// 以及中文、英文、普通和容易误判的 AUDIENCE 图层。
    private static let sampleDXF = dxfDocument([
        (0, "SECTION"), (2, "ENTITIES"),
        (0, "LWPOLYLINE"), (8, "刀线"), (90, "4"), (70, "1"),
        (10, "0"), (20, "0"), (10, "10"), (20, "0"),
        (10, "10"), (20, "10"), (10, "0"), (20, "10"),
        (0, "LWPOLYLINE"), (8, "CUT_LINE"), (90, "4"), (70, "0"),
        (10, "0"), (20, "0"), (10, "5"), (20, "0"),
        (10, "5"), (20, "5"), (10, "0"), (20, "0"),
        (0, "POLYLINE"), (8, "刀线"), (70, "1"),
        (0, "VERTEX"), (8, "刀线"), (10, "0"), (20, "0"),
        (0, "VERTEX"), (8, "刀线"), (10, "2"), (20, "0"),
        (0, "VERTEX"), (8, "刀线"), (10, "2"), (20, "2"),
        (0, "VERTEX"), (8, "刀线"), (10, "0"), (20, "2"),
        (0, "SEQEND"), (8, "刀线"),
        (0, "CIRCLE"), (8, "CUT_LINE"), (10, "5"), (20, "5"), (40, "2"),
        (0, "LINE"), (8, "AUDIENCE"), (10, "0"), (20, "0"), (11, "1"), (21, "1"),
        (0, "SPLINE"), (8, "辅助线"), (70, "0"),
        (10, "0"), (20, "0"), (10, "2"), (20, "2"), (10, "4"), (20, "0"),
        (0, "ARC"), (8, "辅助线"), (10, "0"), (20, "0"), (40, "2"), (50, "0"), (51, "90"),
        (0, "ENDSEC"),
        (0, "EOF")
    ])

    private static let minimalPDF = "%PDF-1.4\n% 自检用最小 PDF\n%%EOF\n"
    private static let minimalAI = "%PDF-1.5\n% 自检用最小 AI 文件（PDF 兼容）\n%%EOF\n"

    private static func dxfDocument(_ groups: [(Int, String)]) -> String {
        groups.map { "\($0.0)\n\($0.1)" }.joined(separator: "\n") + "\n"
    }

    @discardableResult
    private static func writeText(_ text: String, named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: [.atomic])
        return url
    }

    @discardableResult
    private static func writeBytes(_ data: Data, named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: [.atomic])
        return url
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }
}
