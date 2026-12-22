import AppKit
import Combine
import Foundation

@MainActor
final class ImportSession: ObservableObject {
    struct Item: Identifiable {
        let id: UUID
        let sourceURL: URL
        /// Dropped file or folder to scope while copying. Zip entries use the original zip.
        let accessURL: URL
        /// Path stored on the asset, using "/". A loose file is just its name.
        var relativePath: String
        var slot: Slot
        var jobID: UUID?
        var duplicateJobID: UUID?
        var duplicateAssetID: UUID?
        /// Where the same bytes already live, or why this item was skipped.
        var duplicateDescription: String?
        var sameNameDifferentContent: Bool
        var notice: String?
        var skipped: Bool

        var displayName: String { SlotPath.displayName(relativePath) }
    }

    @Published var items: [Item] = []
    @Published var isPresented: Bool = false
    /// Shown in the review sheet when an immediate import fails or a zip could not be expanded.
    @Published var errorMessage: String?

    private var scratchDirectories: [URL] = []

    /// UI path: unzip and hash off the main thread, then reuse the same review rules as `stage`.
    func stageAsync(urls: [URL], preferredJobID: UUID?, preferredSlot: Slot?, store: LibraryStore) async -> Bool {
        store.beginActivity("正在读取放入的文件…")
        defer { store.endActivity() }
        errorMessage = nil
        cleanupScratch()
        var staged: [Item] = []
        var warnings: [String] = []

        for url in urls {
            store.beginActivity("正在读取 \(url.lastPathComponent)…")
            let started = url.startAccessingSecurityScopedResource()
            var collected = await Task.detached(priority: .userInitiated) {
                DropContents.collect(url: url)
            }.value
            var attempts = 0
            while collected.passwordRequired, attempts < 3 {
                let attempt = attempts
                attempts += 1
                guard let password = promptPassword(for: url, attempt: attempt) else { break }
                collected.cleanup()
                collected = await Task.detached(priority: .userInitiated) {
                    DropContents.collect(url: url, password: password)
                }.value
            }
            if started { url.stopAccessingSecurityScopedResource() }
            scratchDirectories.append(contentsOf: collected.scratchDirectories)
            warnings.append(contentsOf: collected.warnings)
            for (index, file) in collected.files.enumerated() {
                store.beginActivity(
                    "正在核对 \(file.relativePath)…",
                    progress: Double(index) / Double(max(collected.files.count, 1))
                )
                let digest = await Task.detached(priority: .utility) {
                    try? ContentHash.sha256Hex(file: file.sourceURL)
                }.value
                if let item = makeItem(
                    file: file,
                    accessURL: url,
                    preferredJobID: preferredJobID,
                    preferredSlot: preferredSlot,
                    store: store,
                    digest: digest
                ) {
                    staged.append(item)
                }
            }
        }

        return await finishStage(staged: staged, warnings: warnings, store: store, backgroundApply: true)
    }

    /// Returns true if the review sheet must be shown.
    /// Files inside a folder or zip are listed one by one. A clean drop with a known job imports immediately.
    func stage(urls: [URL], preferredJobID: UUID?, preferredSlot: Slot?, store: LibraryStore) -> Bool {
        errorMessage = nil
        cleanupScratch()
        var staged: [Item] = []
        var warnings: [String] = []

        for url in urls {
            let collected = withSecurityScope(url) { () -> DropContents in
                var collected = DropContents.collect(url: url)
                var attempts = 0
                while collected.passwordRequired, attempts < 3 {
                    let attempt = attempts
                    attempts += 1
                    guard let password = self.promptPassword(for: url, attempt: attempt) else { break }
                    collected = DropContents.collect(url: url, password: password)
                }
                for file in collected.files {
                    if let item = makeItem(
                        file: file,
                        accessURL: url,
                        preferredJobID: preferredJobID,
                        preferredSlot: preferredSlot,
                        store: store
                    ) {
                        staged.append(item)
                    }
                }
                return collected
            }
            scratchDirectories.append(contentsOf: collected.scratchDirectories)
            warnings.append(contentsOf: collected.warnings)
        }

        return finishStageSync(staged: staged, warnings: warnings, store: store)
    }

    private func finishStage(
        staged: [Item],
        warnings: [String],
        store: LibraryStore,
        backgroundApply: Bool
    ) async -> Bool {
        items = staged
        if !warnings.isEmpty {
            errorMessage = warnings.joined(separator: "\n")
        }

        if staged.isEmpty {
            isPresented = true
            if errorMessage == nil {
                errorMessage = "没有可放入的文件"
            }
            return true
        }

        let contentNeedsReview = !warnings.isEmpty || staged.contains { item in
            item.skipped
                || item.notice != nil
                || item.duplicateJobID != nil
                || item.duplicateAssetID != nil
                || item.sameNameDifferentContent
        }
        let unassigned = staged.contains { !$0.skipped && $0.jobID == nil }
        let everyPendingUnassigned = staged.allSatisfy { $0.skipped || $0.jobID == nil }

        if unassigned && everyPendingUnassigned && warnings.isEmpty && !contentNeedsReview {
            do {
                if try createDefaultJob(store: store) {
                    if backgroundApply {
                        try await applyAsync(store: store, newJob: nil)
                    } else {
                        try apply(store: store, newJob: nil)
                    }
                    store.requestFocusCustomer()
                    return false
                }
            } catch {
                errorMessage = error.localizedDescription
                isPresented = true
                return true
            }
        }

        let needsReview = contentNeedsReview || staged.contains { item in
            !item.skipped && item.jobID == nil
        }
        guard !needsReview else {
            isPresented = true
            return true
        }

        isPresented = false
        do {
            if backgroundApply {
                try await applyAsync(store: store, newJob: nil)
            } else {
                try apply(store: store, newJob: nil)
            }
        } catch {
            errorMessage = error.localizedDescription
            isPresented = true
            return true
        }
        return false
    }

    private func finishStageSync(staged: [Item], warnings: [String], store: LibraryStore) -> Bool {
        items = staged
        if !warnings.isEmpty {
            errorMessage = warnings.joined(separator: "\n")
        }

        if staged.isEmpty {
            isPresented = true
            if errorMessage == nil {
                errorMessage = "没有可放入的文件"
            }
            return true
        }

        let contentNeedsReview = !warnings.isEmpty || staged.contains { item in
            item.skipped
                || item.notice != nil
                || item.duplicateJobID != nil
                || item.duplicateAssetID != nil
                || item.sameNameDifferentContent
        }
        let unassigned = staged.contains { !$0.skipped && $0.jobID == nil }
        let everyPendingUnassigned = staged.allSatisfy { $0.skipped || $0.jobID == nil }

        if unassigned && everyPendingUnassigned && warnings.isEmpty && !contentNeedsReview {
            do {
                if try createDefaultJob(store: store) {
                    try apply(store: store, newJob: nil)
                    store.requestFocusCustomer()
                    return false
                }
            } catch {
                errorMessage = error.localizedDescription
                isPresented = true
                return true
            }
        }

        let needsReview = contentNeedsReview || staged.contains { item in
            !item.skipped && item.jobID == nil
        }
        guard !needsReview else {
            isPresented = true
            return true
        }

        isPresented = false
        do {
            try apply(store: store, newJob: nil)
        } catch {
            errorMessage = error.localizedDescription
            isPresented = true
            return true
        }
        return false
    }

    /// `newJob` is used for items whose `jobID` is nil (the user just created a job in the sheet).
    func apply(store: LibraryStore, newJob: Job?) throws {
        let pending = items.filter { !$0.skipped }
        let missingNames = pending.compactMap { item -> String? in
            (item.jobID ?? newJob?.id) == nil ? item.relativePath : nil
        }
        if !missingNames.isEmpty {
            throw ImportFailure(message: "以下文件还没有工单：\(missingNames.joined(separator: "、"))")
        }

        let focus = focusTarget(in: pending, newJob: newJob)
        // Name a job from its real contents, never from the container archive.
        let ordered = pending.sorted {
            FileKind.isArchiveName($0.relativePath) != FileKind.isArchiveName($1.relativePath)
        }
        var settledTitles = Set<UUID>()
        for item in ordered {
            guard let destination = item.jobID ?? newJob?.id else { continue }
            if settledTitles.contains(destination) { continue }
            let named = try store.fillEmptyTitle(jobID: destination, fromFileName: item.relativePath)
            if named {
                settledTitles.insert(destination)
            }
        }

        for item in pending {
            guard let destination = item.jobID ?? newJob?.id else {
                throw ImportFailure(message: "「\(item.relativePath)」还没有工单")
            }
            let markDuplicateOf: (jobID: UUID, assetID: UUID)?
            if let duplicateJobID = item.duplicateJobID, let duplicateAssetID = item.duplicateAssetID {
                markDuplicateOf = (jobID: duplicateJobID, assetID: duplicateAssetID)
            } else {
                markDuplicateOf = nil
            }
            try withSecurityScope(item.accessURL) {
                _ = try store.importFile(
                    source: item.sourceURL,
                    jobID: destination,
                    slot: item.slot,
                    markDuplicateOf: markDuplicateOf,
                    relativePath: item.relativePath
                )
            }
        }

        items = []
        isPresented = false
        errorMessage = nil
        cleanupScratch()
        if let focus {
            store.noteImported(jobID: focus.jobID, slot: focus.slot)
        }
        store.refreshPreflight()
    }

    func applyAsync(store: LibraryStore, newJob: Job?) async throws {
        store.beginActivity("正在放入文件…")
        defer { store.endActivity() }
        let pending = items.filter { !$0.skipped }
        let missingNames = pending.compactMap { item -> String? in
            (item.jobID ?? newJob?.id) == nil ? item.relativePath : nil
        }
        if !missingNames.isEmpty {
            throw ImportFailure(message: "以下文件还没有工单：\(missingNames.joined(separator: "、"))")
        }

        let focus = focusTarget(in: pending, newJob: newJob)
        let ordered = pending.sorted {
            FileKind.isArchiveName($0.relativePath) != FileKind.isArchiveName($1.relativePath)
        }
        var settledTitles = Set<UUID>()
        for item in ordered {
            guard let destination = item.jobID ?? newJob?.id else { continue }
            if settledTitles.contains(destination) { continue }
            let named = try store.fillEmptyTitle(jobID: destination, fromFileName: item.relativePath)
            if named {
                settledTitles.insert(destination)
            }
        }

        for (index, item) in pending.enumerated() {
            store.beginActivity(
                "正在放入 \(item.relativePath)…",
                progress: Double(index) / Double(max(pending.count, 1))
            )
            guard let destination = item.jobID ?? newJob?.id else {
                throw ImportFailure(message: "「\(item.relativePath)」还没有工单")
            }
            let markDuplicateOf: (jobID: UUID, assetID: UUID)?
            if let duplicateJobID = item.duplicateJobID, let duplicateAssetID = item.duplicateAssetID {
                markDuplicateOf = (jobID: duplicateJobID, assetID: duplicateAssetID)
            } else {
                markDuplicateOf = nil
            }
            _ = try await store.importFileInBackground(
                source: item.sourceURL,
                jobID: destination,
                slot: item.slot,
                markDuplicateOf: markDuplicateOf,
                relativePath: item.relativePath
            )
        }

        items = []
        isPresented = false
        errorMessage = nil
        cleanupScratch()
        if let focus {
            store.noteImported(jobID: focus.jobID, slot: focus.slot)
        }
        store.refreshPreflight()
    }

    /// Customer comes from the configured default, title from the first real file. Used when a drop is not aimed at a job.
    private func createDefaultJob(store: LibraryStore) throws -> Bool {
        guard let title = firstDroppedFileBaseName(), !title.isEmpty else { return false }
        let job = try store.createJob(
            customer: store.defaultCustomer,
            orderNumber: "",
            title: title,
            dueDate: nil
        )
        for item in items where !item.skipped && item.jobID == nil {
            setJob(item.id, job.id)
        }
        return true
    }

    private func focusTarget(in pending: [Item], newJob: Job?) -> (jobID: UUID, slot: Slot)? {
        guard !pending.isEmpty else { return nil }
        var counts: [Slot: Int] = [:]
        var best = pending[0].slot
        var bestCount = 0
        for item in pending {
            counts[item.slot, default: 0] += 1
            if let count = counts[item.slot], count > bestCount {
                bestCount = count
                best = item.slot
            }
        }
        let jobID = pending.first { $0.slot == best }?.jobID ?? newJob?.id
        guard let jobID else { return nil }
        return (jobID, best)
    }

    func cancel() {
        items = []
        isPresented = false
        errorMessage = nil
        cleanupScratch()
    }

    /// Releases unzipped copies after the sheet closes. Skipped when a new review is already open.
    func releaseDroppedCopies() {
        guard !isPresented else { return }
        cleanupScratch()
    }

    /// First real file in this drop, without its extension. Folder and archive names are not used.
    func firstDroppedFileBaseName() -> String? {
        for item in items where !item.skipped {
            if FileKind.isArchiveName(item.relativePath) { continue }
            let base = LibraryStore.titleBase(fromFileName: item.relativePath)
            if !base.isEmpty { return base }
        }
        return nil
    }

    func setSkipped(_ id: UUID, _ skipped: Bool) {
        mutate(id) { $0.skipped = skipped }
    }

    func setSlot(_ id: UUID, _ slot: Slot) {
        mutate(id) { $0.slot = slot }
    }

    func setJob(_ id: UUID, _ jobID: UUID?) {
        mutate(id) { $0.jobID = jobID }
    }

    private func cleanupScratch() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        scratchDirectories.removeAll()
    }

    private func mutate(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func makeItem(
        file: DropContents.File,
        accessURL: URL,
        preferredJobID: UUID?,
        preferredSlot: Slot?,
        store: LibraryStore,
        digest precomputed: String? = nil
    ) -> Item? {
        guard !SlotPath.isHidden(file.relativePath) else { return nil }
        let slot = preferredSlot ?? store.suggestSlot(forFileName: file.relativePath)
        let jobID = preferredJobID
            ?? store.suggestJob(forFileName: file.relativePath)?.id
            ?? store.suggestJob(forFileName: accessURL.lastPathComponent)?.id

        let digest: String
        do {
            if let precomputed, !precomputed.isEmpty {
                digest = precomputed
            } else {
                digest = try ContentHash.sha256Hex(file: file.sourceURL)
            }
        } catch {
            return Item(
                id: UUID(),
                sourceURL: file.sourceURL,
                accessURL: accessURL,
                relativePath: file.relativePath,
                slot: slot,
                jobID: jobID,
                duplicateJobID: nil,
                duplicateAssetID: nil,
                duplicateDescription: description(of: error),
                sameNameDifferentContent: false,
                notice: file.notice,
                skipped: true
            )
        }

        var duplicateJobID: UUID?
        var duplicateAssetID: UUID?
        var duplicateDescription: String?
        if let match = store.findByHash(digest) {
            duplicateJobID = match.job.id
            duplicateAssetID = match.asset.id
            duplicateDescription = Self.sameBytesDescription(job: match.job, asset: match.asset)
        }

        let sameNameDifferentContent = duplicateJobID == nil
            && store.sameNameDifferentContent(fileName: file.relativePath, sha256: digest)

        return Item(
            id: UUID(),
            sourceURL: file.sourceURL,
            accessURL: accessURL,
            relativePath: file.relativePath,
            slot: slot,
            jobID: jobID,
            duplicateJobID: duplicateJobID,
            duplicateAssetID: duplicateAssetID,
            duplicateDescription: duplicateDescription,
            sameNameDifferentContent: sameNameDifferentContent,
            notice: file.notice,
            skipped: duplicateJobID != nil
        )
    }

    private func description(of error: Error) -> String {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "无法读取文件" : trimmed
    }

    private static func sameBytesDescription(job: Job, asset: JobAsset) -> String {
        "与「\(job.customer) / \(job.orderNumber) \(job.title) / \(asset.slot.title) / \(asset.fileName)」内容完全相同"
    }

    /// Modal password prompt for encrypted archives. Cancel keeps the original archive only.
    private func promptPassword(for url: URL, attempt: Int) -> String? {
        let alert = NSAlert()
        alert.messageText = "压缩包需要密码"
        alert.informativeText = attempt == 0
            ? "「\(url.lastPathComponent)」已加密。输入密码后解压；跳过则只保存原压缩包。"
            : "密码不正确，还可尝试 \(3 - attempt) 次。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "跳过")
        let field = NSSecureTextField(string: "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func withSecurityScope<T>(_ url: URL, _ work: () throws -> T) rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try work()
    }
}

private struct ImportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
