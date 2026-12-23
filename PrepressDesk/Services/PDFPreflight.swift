import Foundation
import CoreGraphics

/// Lightweight PDF preflight using CoreGraphics. It reports the risks that matter most
/// at the output stage: RGB color, non-embedded fonts and missing bleed. It is advisory,
/// never blocks a file, and the press house spec remains authoritative.
enum PDFPreflight {
    private static let standard14: Set<String> = [
        "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
        "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique",
        "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic",
        "Symbol", "ZapfDingbats"
    ]

    static func isPDF(_ url: URL) -> Bool {
        isPDF(fileName: url.lastPathComponent)
    }

    static func isPDF(fileName: String) -> Bool {
        (fileName as NSString).pathExtension.lowercased() == "pdf"
    }

    /// Bump when the check logic changes so stale cache entries are never reused.
    static let engineVersion = "3"

    /// Cache key combines content hash, the spec fields that affect findings, and
    /// the selected check set. A bare sha256 key would let the same PDF reuse a
    /// result computed for another customer's bleed spec.
    static func cacheKey(sha256: String, spec: PrintSpec, checks: PreflightChecks) -> String {
        "v\(engineVersion)|\(sha256)|\(spec.preflightFingerprint)|\(checks.fingerprint)"
    }

    static func check(file url: URL, spec: PrintSpec, checks: PreflightChecks = .all) -> [PreflightIssue] {
        guard let doc = CGPDFDocument(url as CFURL) else {
            return [PreflightIssue(
                severity: .warning,
                title: "无法解析 PDF",
                detail: "这个文件可能不是有效的 PDF，已跳过预检。",
                rule: .parse,
                evidence: "CGPDFDocument 无法打开该文件。"
            )]
        }

        let pageCount = doc.numberOfPages
        guard pageCount > 0 else {
            return [PreflightIssue(
                severity: .warning,
                title: "空 PDF",
                detail: "文档没有页面。",
                rule: .empty,
                evidence: "CGPDFDocument.numberOfPages == 0。"
            )]
        }

        var issues: [PreflightIssue] = []
        var rgbPages: [Int] = []
        var missingFontPages: [String: Set<Int>] = [:]
        var lowResByPage: [(page: Int, count: Int)] = []
        var bleedShortPages: [Int] = []
        var checkedFonts = 0

        for pageNumber in 1...pageCount {
            guard let page = doc.page(at: pageNumber), let dict = page.dictionary else { continue }
            guard let resources = dictionary(forKey: "Resources", in: dict) else { continue }

            if checks.rgb {
                var pageUsesRGB = false
                var rgbSpaceNames: Set<String> = []
                if let cs = dictionary(forKey: "ColorSpace", in: resources) {
                    if Self.usesRGB(in: cs) { pageUsesRGB = true }
                    for (name, value) in Self.entries(in: cs) where Self.colorSpaceValueUsesRGB(value) {
                        rgbSpaceNames.insert(name)
                    }
                }
                if Self.pageContentUsesRGB(dict, rgbSpaceNames: rgbSpaceNames) { pageUsesRGB = true }
                if let xobjects = dictionary(forKey: "XObject", in: resources),
                   Self.xObjectsUseRGB(xobjects) { pageUsesRGB = true }
                if pageUsesRGB { rgbPages.append(pageNumber) }
            }
            if checks.lowRes, let xobjects = dictionary(forKey: "XObject", in: resources) {
                let count = Self.countLowResImages(in: xobjects)
                if count > 0 { lowResByPage.append((pageNumber, count)) }
            }
            if checks.fonts, let fonts = dictionary(forKey: "Font", in: resources) {
                for (name, entry) in Self.entries(in: fonts) {
                    guard let fontDict = Self.asDictionary(entry) else { continue }
                    checkedFonts += 1
                    let rawBase = Self.name(forKey: "BaseFont", in: fontDict) ?? name
                    let base = Self.cleanBaseFont(rawBase)
                    if Self.standard14.contains(base) { continue }
                    if let descriptor = Self.dictionary(forKey: "FontDescriptor", in: fontDict),
                       Self.hasEmbeddedFont(in: descriptor) { continue }
                    if Self.cidFontEmbedded(fontDict) { continue }
                    missingFontPages[base, default: []].insert(pageNumber)
                }
            }
            if checks.bleed, Self.pageIsShortOnBleed(dict, spec: spec) { bleedShortPages.append(pageNumber) }
        }

        if checks.rgb, !rgbPages.isEmpty {
            issues.append(PreflightIssue(
                severity: .warning,
                title: "检测到 RGB 颜色",
                detail: "\(rgbPages.count) 个页面使用了 RGB 颜色空间。胶印通常要求 CMYK，请向印刷厂确认其 ICC 与色彩要求。",
                rule: .rgb,
                pages: rgbPages,
                evidence: "第 \(pageList(rgbPages)) 页的资源或内容流出现 DeviceRGB（rg/RG、3 分量 sc 或 DeviceRGB 色彩空间）。"
            ))
        }
        if checks.fonts, !missingFontPages.isEmpty {
            let names = missingFontPages.keys.sorted()
            let pages = Array(Set(missingFontPages.values.flatMap { $0 })).sorted()
            let pageDetail = names.map { name in
                "\(name)（第 \(pageList(missingFontPages[name]?.sorted() ?? [])) 页）"
            }.joined(separator: "、")
            issues.append(PreflightIssue(
                severity: .error,
                title: "字体未嵌入",
                detail: "以下字体没有嵌入，输出时可能被替换：\(names.joined(separator: "、"))",
                rule: .fonts,
                pages: pages,
                evidence: "FontDescriptor 缺少 FontFile/FontFile2/FontFile3，且不是标准 14 字体：\(pageDetail)。"
            ))
        }
        if checks.bleed, !bleedShortPages.isEmpty {
            issues.append(PreflightIssue(
                severity: .warning,
                title: "出血可能不足",
                detail: "\(bleedShortPages.count) 个页面的裁切/媒体框间距小于规范要求的 \(Self.format(spec.bleedMMClamped)) mm。",
                rule: .bleed,
                pages: bleedShortPages,
                evidence: "按客户规范 \(Self.format(spec.bleedMMClamped)) mm 核对第 \(pageList(bleedShortPages)) 页的 TrimBox/BleedBox 与 MediaBox 间距。"
            ))
        }
        if checks.lowRes, !lowResByPage.isEmpty {
            let total = lowResByPage.reduce(0) { $0 + $1.count }
            let pages = lowResByPage.map(\.page)
            let perPage = lowResByPage.map { "第 \($0.page) 页 \($0.count) 张" }.joined(separator: "、")
            issues.append(PreflightIssue(
                severity: .warning,
                title: "疑似低分辨率图片",
                detail: "发现 \(total) 张图片像素尺寸偏低，请放大检查是否低于 300 dpi。",
                rule: .lowRes,
                pages: pages,
                evidence: "\(perPage) 图片的宽或高小于 700 px（按像素阈值提示，需结合成品尺寸人工确认 dpi）。"
            ))
        }
        if checks.selectedCount == 0 {
            issues.append(PreflightIssue(
                severity: .info,
                title: "未启用检查项",
                detail: "在预检面板勾选需要检查的项目。",
                rule: .noChecks,
                evidence: "当前 5 项检查全部关闭。"
            ))
        } else if issues.isEmpty {
            issues.append(PreflightIssue(
                severity: .info,
                title: "基础预检通过",
                detail: "未发现已启用项目的常见问题。共检查 \(pageCount) 页、\(checkedFonts) 处字体引用；TAC 与专色仍需人工或专业软件复核。",
                rule: .passed,
                pages: Array(1...pageCount),
                evidence: "已启用 \(checks.selectedCount) 项检查：\(checks.selectedRules.map(\.title).joined(separator: "、"))；共 \(pageCount) 页、\(checkedFonts) 处字体引用。"
            ))
        }
        // Authoring software / Illustrator version from PDF metadata (advisory only).
        if checks.authoring, let app = authoringApplication(doc) {
            issues.append(PreflightIssue(
                severity: .info,
                title: "制作软件 / AI 版本",
                detail: app,
                rule: .authoring,
                evidence: "PDF Info 字典的 Creator/Producer：\(app)"
            ))
        }
        return issues
    }

    private static func pageList(_ pages: [Int]) -> String {
        let shown = pages.prefix(12).map(String.init).joined(separator: "、")
        return pages.count > 12 ? "\(shown) 等 \(pages.count)" : shown
    }

    /// Reads Producer/Creator from the PDF Info dictionary. Illustrator version
    /// numbers appear here (e.g. "Adobe Illustrator 27.0.0"), which helps confirm
    /// compatibility with the press house's expected AI version.
    private static func authoringApplication(_ doc: CGPDFDocument) -> String? {
        guard let info = doc.info else { return nil }
        let producer = pdfString(forKey: "Producer", in: info)
        let creator = pdfString(forKey: "Creator", in: info)
        let candidate = [creator, producer].compactMap { $0 }.first { !$0.isEmpty }
        guard let candidate else { return nil }
        var detail = "制作软件：\(candidate)"
        if let version = illustratorVersion(from: candidate) {
            detail += "（检测到 Illustrator \(version)）"
        }
        return detail
    }

    /// Extracts an Illustrator major version from strings like "Adobe Illustrator 27.0.0"
    /// or "Illustrator(R) 24.1". Returns nil when the string is unrelated.
    static func illustratorVersion(from text: String) -> String? {
        guard let range = text.range(of: "illustrator", options: .caseInsensitive) else { return nil }
        let tail = text[range.upperBound...]
        // Find the first digit within a short window, then read a version like 27 or 27.0.0.
        guard let digitIndex = tail.firstIndex(where: { $0.isNumber }) else { return nil }
        let prefix = tail[tail.startIndex..<digitIndex]
        guard prefix.count <= 12 else { return nil }
        var version = ""
        for ch in tail[digitIndex...] {
            if ch.isNumber || ch == "." {
                version.append(ch)
            } else {
                break
            }
        }
        return version.isEmpty ? nil : version
    }

    private static func pdfString(forKey key: String, in dict: CGPDFDictionaryRef) -> String? {
        guard let value = object(forKey: key, in: dict) else { return nil }
        if let name = asName(value) { return name }
        var pdfString: CGPDFStringRef?
        if CGPDFObjectGetValue(value, .string, &pdfString), let pdfString,
           let bytes = CGPDFStringGetBytePtr(pdfString) {
            let length = CGPDFStringGetLength(pdfString)
            return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
        }
        return nil
    }

    private static func cleanBaseFont(_ raw: String) -> String {
        if let plus = raw.firstIndex(of: "+") {
            return String(raw[raw.index(after: plus)...])
        }
        return raw
    }

    private static func hasEmbeddedFont(in descriptor: CGPDFDictionaryRef) -> Bool {
        for key in ["FontFile", "FontFile2", "FontFile3"] {
            if CGPDFDictionaryGetObject(descriptor, key, nil) { return true }
        }
        return false
    }

    private static func cidFontEmbedded(_ fontDict: CGPDFDictionaryRef) -> Bool {
        guard let arr = array(forKey: "DescendantFonts", in: fontDict) else { return false }
        for entry in arr {
            guard let cid = asDictionary(entry),
                  let descriptor = dictionary(forKey: "FontDescriptor", in: cid),
                  hasEmbeddedFont(in: descriptor) else { continue }
            return true
        }
        return false
    }

    private static func usesRGB(in dict: CGPDFDictionaryRef) -> Bool {
        if CGPDFDictionaryGetObject(dict, "DeviceRGB", nil) { return true }
        for (_, value) in entries(in: dict) {
            if let nested = asDictionary(value), usesRGB(in: nested) { return true }
        }
        return false
    }

    /// Scans decoded content streams for DeviceRGB color operators (rg/RG/scn with
    /// DeviceRGB). CoreGraphics inline colors do not appear in the Resources dictionary,
    /// so this is the reliable way to catch an RGB-filled PDF.
    private static func pageContentUsesRGB(_ pageDict: CGPDFDictionaryRef, rgbSpaceNames: Set<String>) -> Bool {
        var streams: [CGPDFStreamRef] = []
        if let single = object(forKey: "Contents", in: pageDict), let stream = asStream(single) {
            streams.append(stream)
        } else if let arr = array(forKey: "Contents", in: pageDict) {
            for entry in arr {
                if let stream = asStream(entry) { streams.append(stream) }
            }
        }
        for stream in streams {
            var format: CGPDFDataFormat = .raw
            guard let data = CGPDFStreamCopyData(stream, &format) else { continue }
            let bytes = Array(UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data)))
            let text = String(decoding: bytes, as: UTF8.self)
            if contentHasRGBOperators(text, rgbSpaceNames: rgbSpaceNames) { return true }
        }
        return false
    }

    /// True when a ColorSpace resource value resolves to DeviceRGB (directly or via
    /// an ICCBased/CalRGB alternative).
    private static func colorSpaceValueUsesRGB(_ object: CGPDFObjectRef) -> Bool {
        if let name = asName(object), name == "DeviceRGB" { return true }
        if let arr = asArray(object) {
            for index in 0..<CGPDFArrayGetCount(arr) {
                var item: CGPDFObjectRef?
                if CGPDFArrayGetObject(arr, index, &item), let item, colorSpaceValueUsesRGB(item) { return true }
            }
        }
        return false
    }

    private static func asName(_ object: CGPDFObjectRef) -> String? {
        var pointer: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(object, .name, &pointer), let pointer { return String(cString: pointer) }
        return nil
    }

    private static func contentHasRGBOperators(_ text: String, rgbSpaceNames: Set<String>) -> Bool {
        if text.contains("DeviceRGB") { return true }
        let tokens = tokenize(text)
        // rg/RG are unambiguous DeviceRGB setters.
        if tokens.contains("rg") || tokens.contains("RG") { return true }

        func isNumber(_ s: String) -> Bool { Double(s) != nil }
        for index in 0..<tokens.count {
            let token = tokens[index]
            // "/Cs1 cs|CS": a known RGB color space name.
            if token == "cs" || token == "CS" || token == "scn" || token == "SCN",
               index > 0, rgbSpaceNames.contains(tokens[index - 1]) {
                return true
            }
            // "r g b sc|SC": exactly three operands means DeviceRGB.
            // CMYK uses four, gray uses one, so this avoids false positives.
            if (token == "sc" || token == "SC") && index >= 3,
               isNumber(tokens[index - 1]), isNumber(tokens[index - 2]), isNumber(tokens[index - 3]) {
                let fourBefore = index >= 4 && isNumber(tokens[index - 4])
                if !fourBefore { return true }
            }
        }
        return false
    }

    private static func tokenize(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { result.append(current); current = "" }
        }
        for ch in text {
            if ch == " " || ch == "\n" || ch == "\r" || ch == "\t" || ch == "/" || ch == "[" || ch == "]" || ch == "<" || ch == ">" || ch == "(" || ch == ")" {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return result
    }

    private static func xObjectsUseRGB(_ xobjects: CGPDFDictionaryRef) -> Bool {
        for (_, entry) in entries(in: xobjects) {
            guard let stream = asStream(entry), let info = CGPDFStreamGetDictionary(stream) else { continue }
            if let cs = dictionary(forKey: "ColorSpace", in: info), usesRGB(in: cs) { return true }
        }
        return false
    }

    private static func countLowResImages(in xobjects: CGPDFDictionaryRef) -> Int {
        var count = 0
        for (_, entry) in entries(in: xobjects) {
            guard let stream = asStream(entry), let info = CGPDFStreamGetDictionary(stream) else { continue }
            guard name(forKey: "Subtype", in: info) == "Image" else { continue }
            var width: CGPDFInteger = 0
            var height: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(info, "Width", &width)
            CGPDFDictionaryGetInteger(info, "Height", &height)
            if width > 0 && height > 0 && (width < 700 || height < 700) { count += 1 }
        }
        return count
    }

    private static func pageIsShortOnBleed(_ dict: CGPDFDictionaryRef, spec: PrintSpec) -> Bool {
        guard let media = rect(forKey: "MediaBox", in: dict) else { return false }
        let trim = rect(forKey: "TrimBox", in: dict)
        let bleed = rect(forKey: "BleedBox", in: dict)
        guard let contentBox = trim ?? bleed else { return false }
        guard contentBox.width > 0, contentBox.height > 0 else { return false }
        let pointPerMM: CGFloat = 72.0 / 25.4
        let required = CGFloat(spec.bleedMMClamped) * pointPerMM
        let left = contentBox.minX - media.minX
        let right = media.maxX - contentBox.maxX
        let bottom = contentBox.minY - media.minY
        let top = media.maxY - contentBox.maxY
        return min(left, right, bottom, top) + 0.5 < required
    }

    // MARK: - CoreGraphics helpers (Swift-style API)

    private static func entries(in dict: CGPDFDictionaryRef) -> [(String, CGPDFObjectRef)] {
        let collector = Collector()
        CGPDFDictionaryApplyFunction(dict, { key, value, ctx in
            guard let ctx else { return }
            let box = Unmanaged<Collector>.fromOpaque(ctx).takeUnretainedValue()
            box.items.append((String(cString: key), value))
        }, Unmanaged.passUnretained(collector).toOpaque())
        return collector.items
    }

    private final class Collector {
        var items: [(String, CGPDFObjectRef)] = []
    }

    private static func object(forKey key: String, in dict: CGPDFDictionaryRef) -> CGPDFObjectRef? {
        var value: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dict, key, &value) else { return nil }
        return value
    }

    private static func dictionary(forKey key: String, in dict: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        guard let value = object(forKey: key, in: dict) else { return nil }
        return asDictionary(value)
    }

    private static func array(forKey key: String, in dict: CGPDFDictionaryRef) -> [CGPDFObjectRef]? {
        guard let value = object(forKey: key, in: dict), let arr = asArray(value) else { return nil }
        var result: [CGPDFObjectRef] = []
        for index in 0..<CGPDFArrayGetCount(arr) {
            var item: CGPDFObjectRef?
            if CGPDFArrayGetObject(arr, index, &item), let item { result.append(item) }
        }
        return result
    }

    private static func asDictionary(_ object: CGPDFObjectRef) -> CGPDFDictionaryRef? {
        var dict: CGPDFDictionaryRef?
        if CGPDFObjectGetValue(object, .dictionary, &dict) { return dict }
        if let stream = asStream(object) { return CGPDFStreamGetDictionary(stream) }
        return nil
    }

    private static func asStream(_ object: CGPDFObjectRef) -> CGPDFStreamRef? {
        var stream: CGPDFStreamRef?
        if CGPDFObjectGetValue(object, .stream, &stream) { return stream }
        return nil
    }

    private static func asArray(_ object: CGPDFObjectRef) -> CGPDFArrayRef? {
        var arr: CGPDFArrayRef?
        if CGPDFObjectGetValue(object, .array, &arr) { return arr }
        return nil
    }

    private static func name(forKey key: String, in dict: CGPDFDictionaryRef) -> String? {
        var pointer: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(dict, key, &pointer), let pointer {
            return String(cString: pointer)
        }
        return nil
    }

    private static func rect(forKey key: String, in dict: CGPDFDictionaryRef) -> CGRect? {
        guard let value = object(forKey: key, in: dict), let arr = asArray(value), CGPDFArrayGetCount(arr) >= 4 else { return nil }
        var values: [CGFloat] = []
        for index in 0..<4 {
            var num: CGPDFReal = 0
            if CGPDFArrayGetNumber(arr, index, &num) { values.append(CGFloat(num)) }
        }
        guard values.count == 4 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
    }

    private static func format(_ value: Double) -> String {
        if value.rounded() == value { return "\(Int(value))" }
        return String(format: "%.1f", value)
    }
}
