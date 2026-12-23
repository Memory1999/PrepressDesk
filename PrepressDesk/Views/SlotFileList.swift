import AppKit
import QuickLookUI
import SwiftUI

enum NewDocumentKind: String {
    case word, excel, pdf
}

/// Finder-style file list. NSOutlineView is what makes multi-select, Space for Quick Look,
/// and dragging several real file URLs out reliable.
struct SlotFileBrowser: NSViewRepresentable {
    var job: Job
    var slot: Slot
    var urlForPath: (String) -> URL?
    var slotRoot: URL?
    var query: String = ""
    var typeFilter: String = ""
    /// 目录结构发生显式变化（新建/改名/移动/删除/重扫）时由 store 递增。
    /// 空文件夹没有 JobAsset，必须靠这个版本号触发刷新；普通的文本编辑、
    /// 进度更新和预检回填不应导致目录重扫。
    var directoryRevision: Int = 0
    var onMove: ([FileNode], Slot) -> Void
    var onDelete: ([FileNode]) -> Void
    var onRename: (FileNode, String) -> Void
    var onUnzip: (FileNode) -> Void
    var onDropURLs: ([URL]) -> Void
    var onCreateFolder: (String, String) -> Void   // name, parent relative path
    var onCreateDocument: (String, String, NewDocumentKind) -> Void  // name, parent, kind
    var onTypeFilter: (String) -> Void = { _ in }

    /// Assets narrowed by the current search text and extension filter.
    var filteredJob: Job {
        var result = job
        result.assets = job.assets.filter { asset in
            guard asset.slot == slot else { return false }
            if !query.isEmpty, !asset.fileName.localizedCaseInsensitiveContains(query) { return false }
            if !typeFilter.isEmpty,
               (asset.fileName as NSString).pathExtension.lowercased() != typeFilter { return false }
            return true
        }
        return result
    }

    func makeCoordinator() -> FileBrowserCoordinator {
        FileBrowserCoordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = FileOutlineView()
        outline.bridge = context.coordinator
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsColumnReordering = false
        outline.allowsColumnResizing = true
        outline.allowsColumnSelection = false
        outline.usesAlternatingRowBackgroundColors = true
        outline.style = .inset
        outline.rowHeight = 24
        outline.indentationPerLevel = 16
        outline.indentationMarkerFollowsCell = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.gridStyleMask = []
        outline.headerView = NSTableHeaderView()
        outline.doubleAction = #selector(FileBrowserCoordinator.openSelected(_:))
        outline.target = context.coordinator
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.registerForDraggedTypes([
            .fileURL,
            NSPasteboard.PasteboardType(FileDrag.internalType)
        ])

        let name = NSTableColumn(identifier: .fileName)
        name.title = "名称"
        name.minWidth = 160
        name.width = 320
        name.resizingMask = .autoresizingMask
        outline.addTableColumn(name)
        outline.outlineTableColumn = name

        let kind = NSTableColumn(identifier: .fileKind)
        kind.title = "种类"
        kind.minWidth = 72
        kind.maxWidth = 110
        kind.width = 84
        kind.resizingMask = []
        outline.addTableColumn(kind)

        let size = NSTableColumn(identifier: .fileSize)
        size.title = "大小"
        size.minWidth = 64
        size.maxWidth = 90
        size.width = 72
        size.resizingMask = []
        outline.addTableColumn(size)

        let created = NSTableColumn(identifier: .fileCreated)
        created.title = "创建"
        created.minWidth = 156
        created.maxWidth = 180
        created.width = 168
        created.resizingMask = []
        outline.addTableColumn(created)

        let modified = NSTableColumn(identifier: .fileModified)
        modified.title = "修改"
        modified.minWidth = 156
        modified.maxWidth = 180
        modified.width = 168
        modified.resizingMask = []
        outline.addTableColumn(modified)

        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.documentView = outline
        context.coordinator.outline = outline
        context.coordinator.reload(parent: self)
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.outline = scrollView.documentView as? FileOutlineView
        context.coordinator.outline?.bridge = context.coordinator
        context.coordinator.reload(parent: self)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: FileBrowserCoordinator) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible,
              panel.dataSource === coordinator else { return }
        panel.orderOut(nil)
    }
}

final class FileNode: NSObject {
    let name: String
    let relativePath: String
    let isFolder: Bool
    let assetID: UUID?
    let isDuplicate: Bool
    let createdText: String
    let modifiedText: String
    let kindText: String
    let sizeText: String
    let icon: NSImage
    let url: URL?
    let children: [FileNode]

    init(
        name: String,
        relativePath: String,
        isFolder: Bool,
        assetID: UUID?,
        isDuplicate: Bool,
        createdText: String,
        modifiedText: String,
        kindText: String,
        sizeText: String,
        icon: NSImage,
        url: URL?,
        children: [FileNode]
    ) {
        self.name = name
        self.relativePath = relativePath
        self.isFolder = isFolder
        self.assetID = assetID
        self.isDuplicate = isDuplicate
        self.createdText = createdText
        self.modifiedText = modifiedText
        self.kindText = kindText
        self.sizeText = sizeText
        self.icon = icon
        self.url = url
        self.children = children
    }
}

final class FileOutlineView: NSOutlineView {
    weak var bridge: FileBrowserCoordinator?
    var dropHighlighted = false {
        didSet {
            enclosingScrollView?.wantsLayer = true
            enclosingScrollView?.layer?.borderWidth = dropHighlighted ? 2 : 0
            enclosingScrollView?.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty {
            switch Int(event.keyCode) {
            case 49:
                bridge?.toggleQuickLook()
                return
            case 36, 76:
                bridge?.openSelected(nil)
                return
            case 51, 117:
                bridge?.deleteSelected(nil)
                return
            default:
                break
            }
        }
        if flags.isEmpty || flags == .shift,
           let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let scalar = chars.unicodeScalars.first,
           CharacterSet.alphanumerics.union(.whitespaces).union(CharacterSet(charactersIn: ".-_")).contains(scalar) {
            bridge?.appendTypeFilter(chars)
            return
        }
        if Int(event.keyCode) == 53 {
            bridge?.clearTypeFilter()
            return
        }
        super.keyDown(with: event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        bridge != nil && numberOfSelectedRows > 0
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = bridge
        panel.delegate = bridge
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if panel.dataSource === bridge {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        dropHighlighted = false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 {
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            // Right-click on blank space: clear selection so "新建" targets the slot root.
            selectRowIndexes(IndexSet(), byExtendingSelection: false)
        }
        return menu
    }
}

final class FileBrowserCoordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var parent: SlotFileBrowser
    weak var outline: FileOutlineView?
    private var roots: [FileNode] = []
    private var loadedJobID: UUID?
    private var loadedSlot: Slot?
    private var loadedSnapshot = ""
    private var loadedDirectoryRevision: Int?

    init(parent: SlotFileBrowser) {
        self.parent = parent
    }

    func reload(parent: SlotFileBrowser) {
        self.parent = parent
        let next = Self.snapshot(parent)
        let switching = loadedJobID != parent.job.id || loadedSlot != parent.slot
        let directoryChanged = loadedDirectoryRevision != parent.directoryRevision
        guard switching || next != loadedSnapshot || directoryChanged else { return }
        let expanded = switching ? Set<String>() : expandedPaths()
        let selected = switching ? Set<String>() : selectedPaths()
        loadedJobID = parent.job.id
        loadedSlot = parent.slot
        loadedSnapshot = next
        loadedDirectoryRevision = parent.directoryRevision
        roots = FileTree.nodes(
            job: parent.filteredJob,
            slot: parent.slot,
            urlForPath: parent.urlForPath,
            slotRoot: parent.slotRoot
        )
        outline?.reloadData()
        if switching {
            for node in roots where node.isFolder {
                outline?.expandItem(node)
            }
        } else {
            restoreExpansion(expanded)
            restoreSelection(selected)
        }
    }

    private static func snapshot(_ parent: SlotFileBrowser) -> String {
        let assets = parent.job.assets
            .filter { $0.slot == parent.slot }
            .map { "\($0.id.uuidString)|\($0.fileName)|\($0.isDuplicate)|\($0.slot.rawValue)" }
            .sorted()
            .joined(separator: "\n")
        // 这里只比较内存里的轻量状态。目录扫描由 makeNSView、真正的资产变化
        // 或 directoryRevision 触发，不能放在每次 updateNSView 都会执行的路径里。
        return parent.job.relativePath + "\n" + parent.query + "\n" + parent.typeFilter
            + "\n" + assets
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return roots.count }
        return (item as? FileNode)?.children.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return roots[index] }
        return (item as? FileNode)?.children[index] ?? FileNode(
            name: "",
            relativePath: "",
            isFolder: false,
            assetID: nil,
            isDuplicate: false,
            createdText: FileDateText.missing,
            modifiedText: FileDateText.missing,
            kindText: "",
            sizeText: "",
            icon: NSImage(),
            url: nil,
            children: []
        )
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isFolder ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode, let tableColumn else { return nil }
        if tableColumn.identifier == .fileName {
            let cell = (outlineView.makeView(withIdentifier: .fileName, owner: self) as? NameCellView) ?? NameCellView()
            cell.identifier = .fileName
            cell.configure(node)
            return cell
        }
        let text: String
        switch tableColumn.identifier {
        case .fileCreated: text = node.createdText
        case .fileModified: text = node.modifiedText
        case .fileKind: text = node.kindText
        case .fileSize: text = node.sizeText
        default: text = node.modifiedText
        }
        let field: NSTextField
        if let existing = outlineView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTextField {
            field = existing
        } else {
            field = NSTextField(labelWithString: "")
            field.identifier = tableColumn.identifier
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingTail
        }
        field.stringValue = text
        return field
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? FileNode, let url = node.url else { return nil }
        if hasSelectedAncestor(node) { return nil }
        guard let token = token(for: node) else { return nil }
        return LibraryFileWriter(url: url, token: token)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        session.draggingFormation = .pile
        let pairs: [(URL, String)] = draggedItems.compactMap { item in
            guard let node = item as? FileNode, let url = node.url, let token = token(for: node) else { return nil }
            return (url, token)
        }
        InternalDragBoard.begin(pairs)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        (outlineView as? FileOutlineView)?.dropHighlighted = true
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        (outlineView as? FileOutlineView)?.dropHighlighted = false
        let urls = Self.urls(from: info)
        guard !urls.isEmpty else { return false }
        parent.onDropURLs(urls)
        return true
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible else { return }
        panel.reloadData()
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURLs().count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let urls = previewURLs()
        guard urls.indices.contains(index) else { return nil }
        return urls[index] as NSURL
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let nodes = topmost(selectedNodes())

        // New items are available even on an empty list (or inside a selected folder).
        let newItem = NSMenuItem(title: "新建", action: nil, keyEquivalent: "")
        let newSubmenu = NSMenu()
        newSubmenu.addItem(item("文件夹", #selector(createFolderSelected(_:))))
        newSubmenu.addItem(.separator())
        for (title, raw) in [("Word 文档", "word"), ("Excel 表格", "excel"), ("空白 PDF", "pdf")] {
            let entry = item(title, #selector(createDocumentSelected(_:)))
            entry.representedObject = raw
            newSubmenu.addItem(entry)
        }
        newItem.submenu = newSubmenu
        menu.addItem(newItem)

        guard !nodes.isEmpty else { return }
        menu.addItem(.separator())
        menu.addItem(item("打开", #selector(openSelected(_:))))
        let renameItem = item("重命名…", #selector(renameSelected(_:)))
        renameItem.isEnabled = nodes.count == 1
        menu.addItem(renameItem)
        if nodes.count == 1, !nodes[0].isFolder, FileKind.isArchiveName(nodes[0].name) {
            menu.addItem(item("解压到这里…", #selector(unzipSelected(_:))))
        }
        menu.addItem(item("快速查看", #selector(quickLook(_:))))
        menu.addItem(item("在访达中显示", #selector(revealSelected(_:))))

        let move = NSMenuItem(title: "移到", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for slot in Slot.allCases {
            let entry = NSMenuItem(title: slot.folderName, action: #selector(moveToSlot(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = slot.rawValue
            entry.isEnabled = slot != parent.slot
            submenu.addItem(entry)
        }
        move.submenu = submenu
        menu.addItem(move)

        let copy = item("复制路径", #selector(copyPaths(_:)))
        copy.isEnabled = nodes.contains { $0.url != nil }
        menu.addItem(copy)
        menu.addItem(.separator())
        menu.addItem(item("移除", #selector(deleteSelected(_:))))
    }

    /// New folders/documents go into the selected folder, or the slot root.
    private func creationTargetPath() -> String {
        let nodes = topmost(selectedNodes())
        return (nodes.count == 1 && nodes[0].isFolder) ? nodes[0].relativePath : ""
    }

    @objc func createFolderSelected(_ sender: Any?) {
        let target = creationTargetPath()
        guard let name = askName(title: "新建文件夹", defaultName: "新建文件夹",
                                 hint: target.isEmpty ? "输入文件夹名称" : "在「\(target)」下新建") else { return }
        parent.onCreateFolder(name, target)
    }

    @objc func createDocumentSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = NewDocumentKind(rawValue: raw) else { return }
        let target = creationTargetPath()
        let label: String, ext: String, placeholder: String
        switch kind {
        case .word: label = "Word 文档"; ext = "docx"; placeholder = "新建文档"
        case .excel: label = "Excel 表格"; ext = "xlsx"; placeholder = "新建表格"
        case .pdf: label = "空白 PDF"; ext = "pdf"; placeholder = "新建文稿"
        }
        guard let typed = askName(title: label, defaultName: placeholder,
                                  hint: target.isEmpty ? "文件名（扩展名 .\(ext) 会自动补上）" : "在「\(target)」下新建") else { return }
        let name = (typed as NSString).pathExtension.isEmpty
            ? typed + "." + ext : typed
        parent.onCreateDocument(name, target, kind)
    }

    private func askName(title: String, defaultName: String, hint: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = hint
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(string: defaultName)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    @objc func openSelected(_ sender: Any?) {
        let urls = topmost(selectedNodes()).compactMap(\.url)
        guard !urls.isEmpty else { return }
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func renameSelected(_ sender: Any?) {
        let nodes = topmost(selectedNodes())
        guard nodes.count == 1, let node = nodes.first else { return }
        // Pre-fill without the extension for files so a plain rename cannot drop ".pdf"
        // (which would make the file vanish from PDF preflight). Store also guards this.
        let ext = (node.name as NSString).pathExtension
        let isFile = !node.isFolder && !ext.isEmpty
        let baseName = isFile ? (node.name as NSString).deletingPathExtension : node.name
        let alert = NSAlert()
        alert.messageText = "重命名"
        alert.informativeText = isFile
            ? "输入新的文件名称，扩展名「.\(ext)」会自动保留"
            : "输入新的文件夹名称"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(string: baseName)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        if isFile {
            let typed = (newName as NSString).pathExtension
            if typed.isEmpty {
                newName = (newName as NSString).appendingPathExtension(ext) ?? newName
            } else if typed.caseInsensitiveCompare(ext) != .orderedSame {
                let stem = (newName as NSString).deletingPathExtension
                newName = (stem as NSString).appendingPathExtension(ext) ?? newName
            }
        }
        guard newName != node.name else { return }
        parent.onRename(node, newName)
    }

    @objc func unzipSelected(_ sender: Any?) {
        let nodes = topmost(selectedNodes())
        guard nodes.count == 1, let node = nodes.first else { return }
        parent.onUnzip(node)
    }

    @objc func quickLook(_ sender: Any?) {
        toggleQuickLook()
    }

    @objc func revealSelected(_ sender: Any?) {
        let urls = topmost(selectedNodes()).compactMap(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc func copyPaths(_ sender: Any?) {
        let paths = topmost(selectedNodes()).compactMap { $0.url?.path }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func deleteSelected(_ sender: Any?) {
        let nodes = topmost(selectedNodes())
        guard !nodes.isEmpty else { return }
        parent.onDelete(nodes)
    }

    @objc func moveToSlot(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let slot = Slot(rawValue: raw) else { return }
        let nodes = topmost(selectedNodes())
        guard !nodes.isEmpty else { return }
        parent.onMove(nodes, slot)
    }

    private var typeBuffer = ""
    private var typeClearTask: Task<Void, Never>?

    func appendTypeFilter(_ chars: String) {
        typeBuffer += chars
        parent.onTypeFilter(typeBuffer)
        typeClearTask?.cancel()
        typeClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            typeBuffer = ""
        }
    }

    func clearTypeFilter() {
        typeBuffer = ""
        parent.onTypeFilter("")
    }

    func toggleQuickLook() {
        guard let outline, outline.numberOfSelectedRows > 0 else { return }
        outline.window?.makeFirstResponder(outline)
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    private func token(for node: FileNode) -> String? {
        if node.isFolder {
            return AssetDrag.folderToken(jobID: parent.job.id, slot: parent.slot, relativePath: node.relativePath)
        }
        guard let assetID = node.assetID else { return nil }
        return AssetDrag.fileToken(jobID: parent.job.id, assetID: assetID)
    }

    private func hasSelectedAncestor(_ node: FileNode) -> Bool {
        selectedNodes().contains { other in
            other.isFolder && other.relativePath != node.relativePath && node.relativePath.hasPrefix(other.relativePath + "/")
        }
    }

    private func selectedNodes() -> [FileNode] {
        guard let outline else { return [] }
        return outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? FileNode }
    }

    private func topmost(_ nodes: [FileNode]) -> [FileNode] {
        nodes.filter { node in
            !nodes.contains { other in
                other.isFolder && other.relativePath != node.relativePath && node.relativePath.hasPrefix(other.relativePath + "/")
            }
        }
    }

    private func previewURLs() -> [URL] {
        selectedNodes().compactMap(\.url)
    }

    private func selectedPaths() -> Set<String> {
        Set(selectedNodes().map(\.relativePath))
    }

    private func expandedPaths() -> Set<String> {
        var paths = Set<String>()
        func walk(_ nodes: [FileNode]) {
            for node in nodes where node.isFolder {
                if outline?.isItemExpanded(node) == true {
                    paths.insert(node.relativePath)
                    walk(node.children)
                }
            }
        }
        walk(roots)
        return paths
    }

    private func restoreExpansion(_ paths: Set<String>) {
        func walk(_ nodes: [FileNode]) {
            for node in nodes where node.isFolder && paths.contains(node.relativePath) {
                outline?.expandItem(node)
                walk(node.children)
            }
        }
        walk(roots)
    }

    private func restoreSelection(_ paths: Set<String>) {
        guard let outline, !paths.isEmpty else { return }
        var indexes = IndexSet()
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, paths.contains(node.relativePath) {
                indexes.insert(row)
            }
        }
        outline.selectRowIndexes(indexes, byExtendingSelection: false)
    }

    private static func urls(from info: NSDraggingInfo) -> [URL] {
        let pasteboard = info.draggingPasteboard
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return urls
        }
        var found: [URL] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if let text = item.string(forType: .fileURL), let url = URL(string: text) {
                found.append(url)
            }
        }
        return found
    }
}

private final class NameCellView: NSTableCellView {
    private let badge = NSTextField(labelWithString: "重复")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        let name = NSTextField(labelWithString: "")
        name.translatesAutoresizingMaskIntoConstraints = false
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: NSFont.systemFontSize)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.textColor = .systemOrange
        badge.drawsBackground = true
        badge.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16)
        badge.isBezeled = false
        badge.isBordered = false
        badge.alignment = .center
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = NSStackView(views: [icon, name, badge])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.detachesHiddenViews = true
        addSubview(stack)
        imageView = icon
        textField = name
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            badge.heightAnchor.constraint(equalToConstant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ node: FileNode) {
        imageView?.image = node.icon
        textField?.stringValue = node.name
        badge.isHidden = !node.isDuplicate
        toolTip = node.relativePath
        let duplicate = node.isDuplicate ? "，重复" : ""
        setAccessibilityLabel("\(node.name)\(duplicate)，创建 \(node.createdText)，修改 \(node.modifiedText)")
    }
}

private enum FileTree {
    static func nodes(job: Job, slot: Slot, urlForPath: (String) -> URL?, slotRoot: URL? = nil) -> [FileNode] {
        let assets = job.assets.filter { $0.slot == slot }
        let root = Box("")
        for asset in assets {
            let parts = asset.fileName.split(separator: "/").map(String.init)
            guard !parts.isEmpty else { continue }
            var current = root
            for (index, part) in parts.enumerated() {
                if current.children[part] == nil {
                    current.children[part] = Box(part)
                }
                guard let next = current.children[part] else { continue }
                if index == parts.count - 1 {
                    next.asset = asset
                } else {
                    next.isFolder = true
                }
                current = next
            }
        }
        if let slotRoot { addDiskFolders(root: slotRoot, prefix: "", into: root) }
        return freeze(root, path: "", urlForPath: urlForPath)
    }

    /// Empty folders have no assets, so walk the real slot directory to keep them visible.
    private static func addDiskFolders(root: URL, prefix: String, into box: Box) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let name = entry.lastPathComponent
            guard SlotPath.normalize(name) != nil, !SlotPath.isHidden(name) else { continue }
            let path = prefix.isEmpty ? name : prefix + "/" + name
            var current = box
            for part in path.split(separator: "/").map(String.init) {
                if current.children[part] == nil { current.children[part] = Box(part) }
                guard let next = current.children[part] else { break }
                next.isFolder = true
                current = next
            }
            addDiskFolders(root: entry, prefix: path, into: current)
        }
    }

    static func directorySignature(_ root: URL?) -> String {
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return "" }
        var paths: [String] = []
        if let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    paths.append(String(url.path.dropFirst(root.path.count)))
                }
            }
        }
        return paths.sorted().joined(separator: "\n")
    }

    private static func freeze(_ box: Box, path: String, urlForPath: (String) -> URL?) -> [FileNode] {
        sortedKeys(box.children).compactMap { key in
            guard let child = box.children[key] else { return nil }
            let childPath = path.isEmpty ? key : path + "/" + key
            let children = freeze(child, path: childPath, urlForPath: urlForPath)
            let isFolder = child.isFolder || !children.isEmpty
            let url = urlForPath(childPath)
            let dates = FileDateText.pair(at: url)
            return FileNode(
                name: child.name,
                relativePath: childPath,
                isFolder: isFolder,
                assetID: isFolder ? nil : child.asset?.id,
                isDuplicate: !isFolder && child.asset?.isDuplicate == true,
                createdText: dates.created,
                modifiedText: dates.modified,
                kindText: kindText(name: child.name, folder: isFolder),
                sizeText: sizeText(asset: child.asset, folder: isFolder),
                icon: icon(url: url, folder: isFolder),
                url: url,
                children: children
            )
        }
    }

    private static func kindText(name: String, folder: Bool) -> String {
        if folder { return "文件夹" }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "文件" : ext.uppercased()
    }

    private static func sizeText(asset: JobAsset?, folder: Bool) -> String {
        if folder { return "—" }
        guard let bytes = asset?.byteCount else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func icon(url: URL?, folder: Bool) -> NSImage {
        if let url, FileManager.default.fileExists(atPath: url.path) {
            let image = NSWorkspace.shared.icon(forFile: url.path)
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        let symbol = NSImage(systemSymbolName: folder ? "folder" : "doc", accessibilityDescription: nil) ?? NSImage()
        symbol.size = NSSize(width: 16, height: 16)
        return symbol
    }

    private static func sortedKeys(_ children: [String: Box]) -> [String] {
        children.keys.sorted { lhs, rhs in
            let leftFolder = (children[lhs]?.isFolder ?? false) || !(children[lhs]?.children.isEmpty ?? true)
            let rightFolder = (children[rhs]?.isFolder ?? false) || !(children[rhs]?.children.isEmpty ?? true)
            if leftFolder != rightFolder { return leftFolder }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private final class Box {
        var name: String
        var asset: JobAsset?
        var isFolder = false
        var children: [String: Box] = [:]
        init(_ name: String) { self.name = name }
    }
}

private extension NSUserInterfaceItemIdentifier {
    static let fileName = NSUserInterfaceItemIdentifier("name")
    static let fileKind = NSUserInterfaceItemIdentifier("kind")
    static let fileSize = NSUserInterfaceItemIdentifier("size")
    static let fileCreated = NSUserInterfaceItemIdentifier("created")
    static let fileModified = NSUserInterfaceItemIdentifier("modified")
}
