import AppKit
import Combine
import Foundation

struct SelfCheckFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

enum LibraryHit {
    case file(slot: Slot, assetID: UUID)
    case folder(slot: Slot, relativePath: String)
    case insideLibrary
}

enum LibraryError: LocalizedError {
    case message(String)
    case passwordRequired

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .passwordRequired: return "压缩包已加密，需要密码"
        }
    }

    static let noLibrary = LibraryError.message("还没有选择库文件夹")
    static let jobNotFound = LibraryError.message("找不到这张工单")
    static let missingFile = LibraryError.message("找不到文件")
    static let missingFolder = LibraryError.message("找不到工单文件夹")
    static let duplicateFolder = LibraryError.message("已经有同名工单文件夹")
    static let needName = LibraryError.message("请填写客户和标题")
    static func incomplete(_ gaps: String) -> LibraryError {
        .message("还不能完成：\(gaps)")
    }
}

struct RemovalUndo {
    var jobID: UUID
    var restored: [(asset: JobAsset, trashURL: URL, originalURL: URL)]
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var libraryURL: URL?
    @Published var jobs: [Job] = []
    @Published var selectedJobID: UUID?
    @Published var loadError: String?
    @Published var slotRules: SlotRules = .default
    @Published var defaultCustomer: String = JobDefaults.customer
    @Published var printSpecs: [String: PrintSpec] = [:]
    /// User-added box-type options shared across all jobs.
    @Published var customBoxes: [String] = []
    /// User-added paper options shared across all jobs.
    @Published var customPapers: [String] = []
    /// User-added finishing options shared across all jobs (legacy flat "自定义" group).
    @Published var customFinishing: [String] = []
    /// User-added finishing groups, e.g. 「我的工艺」.
    @Published var customFinishingGroups: [String] = []
    /// User-added finishing options under a specific group, e.g. 覆膜 → 彩虹膜.
    @Published var customFinishingByGroup: [String: [String]] = [:]
    /// Built-in finishing options the shop does not need; hidden from pickers.
    @Published var hiddenFinishingOptions: [String] = []
    /// User-added sub-styles keyed by box type (彩盒 → 小盒/中盒...).
    @Published var customStylesByBox: [String: [String]] = [:]
    /// Preflight findings keyed by asset sha256, computed off the main thread.
    @Published var preflightCache: [String: [PreflightIssue]] = [:]
    /// User-selected preflight checks; changing them clears the cache.
    @Published var preflightChecks = PreflightChecks.all
    @Published var reminderHour: Int = 17
    @Published var reminderMinute: Int = 30
    @Published var dailyReminderEnabled: Bool = true
    @Published var sidebarTab: SidebarTab = .today
    @Published var sortMode: JobSortMode = .createdDesc
    @Published var searchText: String = ""
    /// Bumped when the File menu asks for a new job or for search focus.
    @Published var newJobRequest = 0
    @Published var focusSearchRequest = 0
    /// Set after a successful import so the open job can show that slot.
    @Published var reveal: RevealRequest?

    struct RevealRequest: Equatable {
        var jobID: UUID
        var slot: Slot
        var token: Int
    }

    /// When false, `useLibrary(at:)` reloads without writing the user's bookmark.
    private var persistsLibraryChoice = true
    /// Self-check must not replace the user's pending daily notification.
    private var updatesNotifications = true
    private var scopedURL: URL?
    private var scopeStarted = false
    private let fileManager = FileManager.default

    private static var didPostLaunchSummary = false
    private var revealToken = 0
    /// Jobs whose identity was just changed inside the app. Disk resync must not
    /// overwrite their title/customer from the folder name while the edit is fresh.
    private var recentlyRenamed: [UUID: Date] = [:]

    private enum Keys {
        static let bookmark = "prepress.libraryBookmark"
        static let path = "prepress.libraryPath"
        static let rules = "prepress.slotRules"
        static let defaultCustomer = "prepress.defaultCustomer"
        static let printSpecs = "prepress.printSpecs"
        static let reminderHour = "prepress.reminderHour"
        static let reminderMinute = "prepress.reminderMinute"
        static let reminderEnabled = "prepress.reminderEnabled"
        static let sortMode = "prepress.sortMode"
        static let customBoxes = "prepress.customBoxes"
        static let customPapers = "prepress.customPapers"
        static let customFinishing = "prepress.customFinishing"
        static let customFinishingGroups = "prepress.customFinishingGroups"
        static let customFinishingByGroup = "prepress.customFinishingByGroup"
        static let hiddenFinishingOptions = "prepress.hiddenFinishingOptions"
        static let customStylesByBox = "prepress.customStylesByBox"
        static let preflightChecks = "prepress.preflightChecks"
        static let all = [bookmark, path, rules, defaultCustomer, printSpecs, reminderHour, reminderMinute, reminderEnabled, sortMode, customBoxes, customPapers, customFinishing, customFinishingGroups, customFinishingByGroup, hiddenFinishingOptions, customStylesByBox, preflightChecks]
    }

    init() {
        loadPersistedSettings()
    }

    /// Jobs the user has not marked complete. Rush first, then overdue, then due today, then newest.
    var incompleteJobs: [Job] {
        queued(jobs.filter { $0.completedAt == nil })
    }

    /// Same set the 今天 sidebar and the menu bar count show.
    var todayJobs: [Job] {
        let now = Date()
        return queued(jobs.filter { $0.belongsInToday(on: now) })
    }

    @Published var activityMessage: String?
    @Published var activityProgress: Double?
    @Published var focusCustomerRequest = 0
    private var isResyncing = false
    private var undoRemoval: RemovalUndo?
    private var precomputedHashes: [String: (String, Int64)] = [:]

    func requestNewJob() {
        newJobRequest += 1
    }

    func requestFocusSearch() {
        focusSearchRequest += 1
    }

    func setSortMode(_ mode: JobSortMode) {
        sortMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Keys.sortMode)
        sortJobs()
    }

    /// Sorts the in-memory job list by the chosen mode. Call instead of ad-hoc sorts.
    func sortJobs() {
        switch sortMode {
        case .createdDesc:
            jobs.sort { $0.createdAt > $1.createdAt }
        case .createdAsc:
            jobs.sort { $0.createdAt < $1.createdAt }
        case .modifiedDesc:
            jobs.sort { $0.modifiedAt > $1.modifiedAt }
        case .dueDate:
            jobs.sort { lhs, rhs in
                let l = lhs.dueDate ?? Date.distantFuture
                let r = rhs.dueDate ?? Date.distantFuture
                if l != r { return l < r }
                return lhs.createdAt > rhs.createdAt
            }
        case .manual:
            jobs.sort { lhs, rhs in
                if lhs.manualOrder != rhs.manualOrder { return lhs.manualOrder < rhs.manualOrder }
                return lhs.createdAt > rhs.createdAt
            }
        }
    }

    /// Reorders a job within the manual sort. Assigns contiguous manualOrder values
    /// to every job in the current visible order so the move sticks.
    func moveJob(jobID: UUID, beforeJobID: UUID?) throws {
        guard let storeLibraryURL = libraryURL else { throw LibraryError.noLibrary }
        guard jobs.contains(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        // Switching to manual preserves the current visible order as the baseline.
        if sortMode != .manual {
            for (index, _) in jobs.enumerated() { jobs[index].manualOrder = index }
            sortMode = .manual
            UserDefaults.standard.set(sortMode.rawValue, forKey: Keys.sortMode)
        }
        var order = jobs.sorted { $0.manualOrder < $1.manualOrder }
        guard let from = order.firstIndex(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        let moved = order.remove(at: from)
        let target: Int
        if let before = beforeJobID, let index = order.firstIndex(where: { $0.id == before }) {
            target = index
        } else {
            target = order.count
        }
        order.insert(moved, at: min(target, order.count))
        for (index, _) in order.enumerated() {
            let id = order[index].id
            if let storage = jobs.firstIndex(where: { $0.id == id }) {
                jobs[storage].manualOrder = index
                // Ordering only: persist without bumping modifiedAt.
                try? writeJobFile(jobs[storage], libraryURL: storeLibraryURL)
            }
        }
        sortJobs()
    }

    func revealSelectedJob() {
        guard let id = selectedJobID, let job = jobs.first(where: { $0.id == id }) else { return }
        revealJob(job)
    }

    func noteImported(jobID: UUID, slot: Slot) {
        searchText = ""
        selectedJobID = jobID
        revealToken += 1
        reveal = RevealRequest(jobID: jobID, slot: slot, token: revealToken)
    }

    private func queued(_ list: [Job]) -> [Job] {
        // In manual mode respect the user's order; jobs are already sorted by sortJobs().
        if sortMode == .manual { return list }
        let now = Date()
        return list.sorted { Job.queueIsBefore($0, $1, now: now) }
    }

    // MARK: - Library location

    func restore() {
        loadPersistedSettings()
        if let url = resolveStoredLibraryURL() {
            beginSecurityScope(url)
            libraryURL = url
            if fileManager.fileExists(atPath: url.path) {
                reload()
                resyncFromDisk()
                refreshPreflight()
            } else {
                jobs = []
                loadError = "库文件夹不存在：\(url.path)"
                scheduleReminder()
            }
        }
        Notifier.requestAuthorization()
        postLaunchSummaryIfNeeded()
    }

    func chooseLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = "选择存放印前库的文件夹"
        if let libraryURL {
            panel.directoryURL = libraryURL
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setLibrary(url)
    }

    func setLibrary(_ url: URL) {
        useLibrary(at: url)
    }

    func useLibrary(at url: URL) {
        beginSecurityScope(url)
        libraryURL = url
        if persistsLibraryChoice {
            saveBookmark(for: url)
        }
        reload()
    }

    func reload() {
        guard let libraryURL else { return }
        guard fileManager.fileExists(atPath: libraryURL.path) else {
            jobs = []
            loadError = "库文件夹不存在"
            scheduleReminder()
            return
        }
        do {
            let (loaded, problems) = try scan(libraryURL)
            jobs = loaded
            sortJobs()
            loadError = problems.isEmpty ? nil : problems.joined(separator: "\n")
            if let selectedJobID, !jobs.contains(where: { $0.id == selectedJobID }) {
                self.selectedJobID = nil
            }
        } catch {
            jobs = []
            loadError = error.localizedDescription
        }
        scheduleReminder()
    }

    // MARK: - Disk resync

    /// Reconcile job folders on disk with job.json. Picks up files the user added or
    /// extracted in Finder, drops assets deleted on disk, and adopts folder renames made
    /// in Finder (folder name is the source of truth for customer/order/title).
    /// Existing assets keep their cached hash so large prepress files are not re-hashed.
    @discardableResult
    func resyncFromDisk() -> Int {
        guard let libraryURL, fileManager.fileExists(atPath: libraryURL.path) else { return 0 }
        var diskJobs: [Job]
        do {
            diskJobs = try scan(libraryURL).jobs
        } catch {
            return 0
        }

        var changed = 0
        var syncedByID: [UUID: Job] = [:]

        for diskJob in diskJobs {
            // job.json decodes old identity fields; the folder path from scan() is authoritative.
            var result = diskJob
            let folder = url(relativePath: diskJob.relativePath, in: libraryURL)
            let diskCustomer = folder.deletingLastPathComponent().lastPathComponent
            let diskFolder = folder.lastPathComponent
            var identityChanged = false
            let freshlyRenamedInApp: Bool = {
                guard let at = recentlyRenamed[diskJob.id] else { return false }
                return Date().timeIntervalSince(at) < 10
            }()
            if !freshlyRenamedInApp && diskCustomer != diskJob.customer && !diskCustomer.isEmpty {
                result.customer = diskCustomer
                identityChanged = true
            }
            // A rename is detected only when the on-disk folder name no longer matches
            // what the job fields would produce. Untouched jobs keep their identity.
            let expectedFolder = (makeRelativePath(
                customer: diskJob.customer,
                orderNumber: diskJob.orderNumber,
                title: diskJob.title
            ) as NSString).lastPathComponent
            if !freshlyRenamedInApp && !diskFolder.isEmpty && diskFolder != expectedFolder {
                result.title = diskFolder
                identityChanged = true
            }

            var newAssets: [JobAsset] = []
            for slot in Slot.allCases {
                let slotURL = folder.appendingPathComponent(slot.folderName, isDirectory: true)
                let onDisk = Self.relativeFiles(in: slotURL, fileManager: fileManager)
                var existing: [String: JobAsset] = [:]
                for asset in diskJob.assets where asset.slot == slot {
                    existing[asset.fileName] = asset
                }
                for name in onDisk.sorted() {
                    if let asset = existing[name] {
                        newAssets.append(asset)
                        continue
                    }
                    let fileURL = SlotPath.appending(name, to: slotURL) ?? slotURL.appendingPathComponent(name)
                    let hash: String
                    let bytes: Int64
                    if let cached = precomputedHashes[fileURL.path] {
                        hash = cached.0
                        bytes = cached.1
                    } else {
                        hash = (try? ContentHash.sha256Hex(file: fileURL)) ?? ""
                        bytes = (try? byteCount(of: fileURL)) ?? 0
                    }
                    let duplicate = findByHash(hash)
                    newAssets.append(JobAsset(
                        id: UUID(),
                        slot: slot,
                        fileName: name,
                        sha256: hash,
                        byteCount: bytes,
                        addedAt: Date(),
                        isDuplicate: duplicate != nil,
                        duplicateOfJobID: duplicate?.job.id,
                        duplicateOfAssetID: duplicate?.asset.id
                    ))
                }
            }

            let before = Set(diskJob.assets.map(\.id))
            let after = Set(newAssets.map(\.id))
            let assetsChanged = before != after
            result.assets = newAssets
            if identityChanged || assetsChanged {
                try? writeJobFile(result, libraryURL: libraryURL)
                changed += 1
            }
            syncedByID[diskJob.id] = result
        }

        var merged: [Job] = Array(syncedByID.values)
        // Drop jobs whose folders were deleted in Finder. Keep a job only when the
        // folder is still on disk but job.json could not be read this pass.
        for job in jobs where syncedByID[job.id] == nil {
            let folder = url(relativePath: job.relativePath, in: libraryURL)
            if fileManager.fileExists(atPath: folder.path) {
                merged.append(job)
            } else {
                changed += 1
            }
        }

        if changed > 0 || merged.count != jobs.count {
            jobs = merged
            sortJobs()
            if let selectedJobID, !jobs.contains(where: { $0.id == selectedJobID }) {
                self.selectedJobID = nil
            }
            scheduleReminder()
            refreshPreflight()
        }
        precomputedHashes.removeAll()
        return changed
    }

    /// Regular, non-hidden files under a slot folder, as normalized relative paths.
    private static func relativeFiles(in root: URL, fileManager: FileManager) -> Set<String> {
        var result = Set<String>()
        guard fileManager.fileExists(atPath: root.path) else { return result }
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return result }
        let rootPath = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            if url.lastPathComponent.hasPrefix(".") { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true || values?.isRegularFile != true { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath) else { continue }
            let relative = String(path.dropFirst(rootPath.count))
            if let normalized = SlotPath.normalize(relative) { result.insert(normalized) }
        }
        return result
    }

    // MARK: - Jobs

    @discardableResult
    func createJob(customer: String, orderNumber: String, title: String, dueDate: Date?) throws -> Job {
        guard let libraryURL else { throw LibraryError.noLibrary }
        let customer = customer.trimmingCharacters(in: .whitespacesAndNewlines)
        let orderNumber = Self.storedOrderNumber(orderNumber)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !customer.isEmpty, !title.isEmpty else { throw LibraryError.needName }

        let relativePath = makeRelativePath(customer: customer, orderNumber: orderNumber, title: title)
        let folder = url(relativePath: relativePath, in: libraryURL)
        if fileManager.fileExists(atPath: folder.path) {
            throw LibraryError.duplicateFolder
        }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)

        let job = Job(
            id: UUID(),
            customer: customer,
            orderNumber: orderNumber,
            title: title,
            dueDate: dueDate,
            createdAt: Date(),
            note: "",
            relativePath: relativePath,
            waiveDieLine: false,
            waiveProcess: false,
            clientSentAt: nil,
            clientNote: "",
            colleagueSentAt: nil,
            colleagueNote: "",
            links: [],
            assets: [],
            completedAt: nil
        )
        try ensureSlotFolders(for: job, libraryURL: libraryURL)
        try writeJobFile(job, libraryURL: libraryURL)
        jobs.append(job)
        sortJobs()
        selectedJobID = job.id
        scheduleReminder()
        return job
    }

    func save(_ job: Job) throws {
        guard let libraryURL else { throw LibraryError.noLibrary }
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else {
            throw LibraryError.jobNotFound
        }

        var updated = job
        updated.modifiedAt = Date()
        updated.customer = updated.customer.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.orderNumber = Self.storedOrderNumber(updated.orderNumber)
        updated.title = updated.title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.quantity = updated.quantity.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.material = updated.material.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.customer.isEmpty, !updated.title.isEmpty else { throw LibraryError.needName }

        let desired = makeRelativePath(
            customer: updated.customer,
            orderNumber: updated.orderNumber,
            title: updated.title
        )
        if desired != updated.relativePath {
            try moveJobFolder(from: updated.relativePath, to: desired, libraryURL: libraryURL)
            let previousPath = updated.relativePath
            updated.relativePath = desired
            recentlyRenamed[updated.id] = Date()
            do {
                try ensureSlotFolders(for: updated, libraryURL: libraryURL)
                try writeJobFile(updated, libraryURL: libraryURL)
            } catch {
                try? moveJobFolder(from: desired, to: previousPath, libraryURL: libraryURL)
                throw error
            }
        } else {
            try ensureSlotFolders(for: updated, libraryURL: libraryURL)
            try writeJobFile(updated, libraryURL: libraryURL)
        }

        jobs[index] = updated
        sortJobs()
        scheduleReminder()
    }

    func deleteJob(_ jobID: UUID) throws {
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        if let folder = jobFolderURL(job), fileManager.fileExists(atPath: folder.path) {
            try fileManager.trashItem(at: folder, resultingItemURL: nil)
        }
        jobs.removeAll { $0.id == jobID }
        if selectedJobID == jobID {
            selectedJobID = nil
        }
        scheduleReminder()
    }

    func revealJob(_ job: Job) {
        guard let folder = jobFolderURL(job) else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
    }

    // MARK: - Files

    @discardableResult
    func importFile(
        source: URL,
        jobID: UUID,
        slot: Slot,
        markDuplicateOf: (jobID: UUID, assetID: UUID)?,
        relativePath: String? = nil
    ) throws -> JobAsset {
        guard libraryURL != nil else { throw LibraryError.noLibrary }
        guard jobs.contains(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        if FileKind.isExplodableFolder(source) {
            throw LibraryError.message("不能把文件夹当作一个文件放入")
        }
        let preferred = relativePath ?? source.lastPathComponent
        guard let normalized = SlotPath.normalize(preferred) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        if SlotPath.isHidden(normalized) {
            throw LibraryError.message("不能放入隐藏文件")
        }

        let asset = try withAccess(to: source) { () throws -> JobAsset in
            guard fileManager.fileExists(atPath: source.path) else { throw LibraryError.missingFile }
            guard let job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
            guard let folder = jobFolderURL(job) else { throw LibraryError.noLibrary }

            let slotFolder = folder.appendingPathComponent(slot.folderName, isDirectory: true)
            try fileManager.createDirectory(at: slotFolder, withIntermediateDirectories: true)
            let storedName = uniqueRelativeFilePath(preferred: normalized, in: slotFolder)
            guard let destination = SlotPath.appending(storedName, to: slotFolder) else {
                throw LibraryError.message("路径不能超出这个位置")
            }
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: source, to: destination)

            let digest: String
            let bytes: Int64
            do {
                digest = try ContentHash.sha256Hex(file: destination)
                bytes = try byteCount(of: destination)
            } catch {
                try? fileManager.removeItem(at: destination)
                throw error
            }

            return JobAsset(
                id: UUID(),
                slot: slot,
                fileName: storedName,
                sha256: digest,
                byteCount: bytes,
                addedAt: Date(),
                isDuplicate: markDuplicateOf != nil,
                duplicateOfJobID: markDuplicateOf?.jobID,
                duplicateOfAssetID: markDuplicateOf?.assetID
            )
        }

        do {
            try mutate(jobID) { job in
                job.assets.append(asset)
            }
        } catch {
            if let job = jobs.first(where: { $0.id == jobID }),
               let folder = jobFolderURL(job) {
                let slotFolder = folder.appendingPathComponent(slot.folderName, isDirectory: true)
                if let destination = SlotPath.appending(asset.fileName, to: slotFolder) {
                    try? fileManager.removeItem(at: destination)
                }
            }
            throw error
        }
        refreshPreflight()
        return asset
    }

    /// Copy and hash off the main thread, then register the asset on the main actor.
    func importFileInBackground(
        source: URL,
        jobID: UUID,
        slot: Slot,
        markDuplicateOf: (jobID: UUID, assetID: UUID)?,
        relativePath: String? = nil
    ) async throws -> JobAsset {
        guard libraryURL != nil else { throw LibraryError.noLibrary }
        guard jobs.contains(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        if FileKind.isExplodableFolder(source) {
            throw LibraryError.message("不能把文件夹当作一个文件放入")
        }
        let preferred = relativePath ?? source.lastPathComponent
        guard let normalized = SlotPath.normalize(preferred) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        if SlotPath.isHidden(normalized) {
            throw LibraryError.message("不能放入隐藏文件")
        }
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        guard let folder = jobFolderURL(job) else { throw LibraryError.noLibrary }
        let slotFolder = folder.appendingPathComponent(slot.folderName, isDirectory: true)
        try fileManager.createDirectory(at: slotFolder, withIntermediateDirectories: true)
        let storedName = uniqueRelativeFilePath(preferred: normalized, in: slotFolder)
        guard let destination = SlotPath.appending(storedName, to: slotFolder) else {
            throw LibraryError.message("路径不能超出这个位置")
        }

        let copied: (String, Int64) = try await Task.detached(priority: .userInitiated) {
            let started = source.startAccessingSecurityScopedResource()
            defer { if started { source.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            guard fm.fileExists(atPath: source.path) else { throw LibraryError.missingFile }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
            do {
                let digest = try ContentHash.sha256Hex(file: destination)
                let values = try destination.resourceValues(forKeys: [.fileSizeKey])
                return (digest, Int64(values.fileSize ?? 0))
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }
        }.value

        let asset = JobAsset(
            id: UUID(),
            slot: slot,
            fileName: storedName,
            sha256: copied.0,
            byteCount: copied.1,
            addedAt: Date(),
            isDuplicate: markDuplicateOf != nil,
            duplicateOfJobID: markDuplicateOf?.jobID,
            duplicateOfAssetID: markDuplicateOf?.assetID
        )
        do {
            try mutate(jobID) { job in
                job.assets.append(asset)
            }
        } catch {
            try? fileManager.removeItem(at: destination)
            throw error
        }
        refreshPreflight()
        return asset
    }

    func unzipAssetInBackground(jobID: UUID, assetID: UUID, password: String? = nil) async throws -> Int {
        beginActivity("正在解压…")
        defer { endActivity() }
        guard let job = jobs.first(where: { $0.id == jobID }),
              let asset = job.assets.first(where: { $0.id == assetID }) else {
            throw LibraryError.jobNotFound
        }
        guard let archiveURL = assetURL(asset: asset, job: job),
              FileKind.isArchive(archiveURL) else {
            throw LibraryError.message("只有压缩包可以解压")
        }
        let collected = await Task.detached(priority: .userInitiated) {
            DropContents.collect(url: archiveURL, password: password)
        }.value
        defer { collected.cleanup() }
        if collected.passwordRequired { throw LibraryError.passwordRequired }
        guard collected.warnings.isEmpty || !collected.files.isEmpty else {
            throw LibraryError.message(collected.warnings.joined(separator: "；"))
        }
        guard !collected.files.isEmpty else { throw LibraryError.message("压缩包里没有可放入的文件") }

        var imported = 0
        let existingHashes = Set(
            (jobs.first(where: { $0.id == jobID })?.assets ?? [])
                .map(\.sha256)
                .filter { !$0.isEmpty }
                .map { $0.lowercased() }
        )
        for (index, file) in collected.files.enumerated() {
            beginActivity("正在放入解压文件…", progress: Double(index) / Double(max(collected.files.count, 1)))
            guard SlotPath.normalize(file.relativePath) != nil else { continue }
            let digest = await Task.detached(priority: .utility) {
                (try? ContentHash.sha256Hex(file: file.sourceURL)) ?? ""
            }.value
            if !digest.isEmpty, existingHashes.contains(digest.lowercased()) { continue }
            if jobs.first(where: { $0.id == jobID })?.assets.contains(where: {
                $0.slot == asset.slot && $0.fileName == file.relativePath
            }) == true {
                continue
            }
            _ = try await importFileInBackground(
                source: file.sourceURL,
                jobID: jobID,
                slot: asset.slot,
                markDuplicateOf: nil,
                relativePath: file.relativePath
            )
            imported += 1
        }
        if imported > 0 {
            try? deleteAsset(jobID: jobID, assetID: assetID)
        }
        refreshPreflight()
        return imported
    }

    func moveAsset(jobID: UUID, assetID: UUID, to slot: Slot) throws {
        guard var job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        guard let index = job.assets.firstIndex(where: { $0.id == assetID }) else {
            throw LibraryError.message("找不到这个文件")
        }
        if job.assets[index].slot == slot { return }
        guard let normalized = SlotPath.normalize(job.assets[index].fileName) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        guard let source = assetURL(asset: job.assets[index], job: job) else { throw LibraryError.noLibrary }
        guard fileManager.fileExists(atPath: source.path) else { throw LibraryError.missingFile }
        guard let folder = jobFolderURL(job) else { throw LibraryError.noLibrary }

        let destinationDir = folder.appendingPathComponent(slot.folderName, isDirectory: true)
        try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let storedName = uniqueRelativeFilePath(preferred: normalized, in: destinationDir)
        guard let destination = SlotPath.appending(storedName, to: destinationDir) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.moveItem(at: source, to: destination)
        job.assets[index].slot = slot
        job.assets[index].fileName = storedName
        do {
            try save(job)
        } catch {
            try? fileManager.moveItem(at: destination, to: source)
            throw error
        }
    }

    /// Moves every file under `relativeFolder` to another slot and moves that directory on disk.
    func moveFolder(jobID: UUID, from sourceSlot: Slot, relativeFolder: String, to destinationSlot: Slot) throws {
        guard let relativeFolder = SlotPath.normalize(relativeFolder) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        guard var job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        if sourceSlot == destinationSlot { return }

        let prefix = relativeFolder + "/"
        let indexes = job.assets.indices.filter { index in
            let asset = job.assets[index]
            return asset.slot == sourceSlot && asset.fileName.hasPrefix(prefix)
        }
        guard !indexes.isEmpty else { throw LibraryError.message("这个文件夹里没有文件") }
        guard let folder = jobFolderURL(job) else { throw LibraryError.noLibrary }

        let sourceRoot = folder.appendingPathComponent(sourceSlot.folderName, isDirectory: true)
        let destinationRoot = folder.appendingPathComponent(destinationSlot.folderName, isDirectory: true)
        guard let sourceDir = SlotPath.appending(relativeFolder, to: sourceRoot) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        guard fileManager.fileExists(atPath: sourceDir.path) else { throw LibraryError.missingFolder }
        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)

        let storedFolder = uniqueFolderPath(preferred: relativeFolder, in: destinationRoot)
        guard let destinationDir = SlotPath.appending(storedFolder, to: destinationRoot) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        try fileManager.createDirectory(
            at: destinationDir.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.moveItem(at: sourceDir, to: destinationDir)

        let newPrefix = storedFolder + "/"
        for index in indexes {
            let suffix = String(job.assets[index].fileName.dropFirst(prefix.count))
            job.assets[index].slot = destinationSlot
            job.assets[index].fileName = newPrefix + suffix
        }
        do {
            try save(job)
        } catch {
            try? fileManager.moveItem(at: destinationDir, to: sourceDir)
            throw error
        }
    }

    /// Renames a file or a folder inside a slot, updating both disk and the stored
    /// relative paths of every affected asset. `newName` is a single path component.
    func renameNode(jobID: UUID, slot: Slot, relativePath: String, newName: String) throws {
        let oldRelative = relativePath
        guard let oldRelative = SlotPath.normalize(oldRelative) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        var trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, SlotPath.normalize(trimmed) == trimmed, !SlotPath.isHidden(trimmed) else {
            throw LibraryError.message("名字不能为空，也不能包含 / 或 \\ 等特殊字符")
        }
        // Files must keep their extension: dropping ".pdf" would silently remove the
        // asset from PDF preflight. The UI pre-fills the basename, but guard here too.
        if let oldExt = (oldRelative as NSString).pathExtension.isEmpty
            ? nil : (oldRelative as NSString).pathExtension {
            let newExt = (trimmed as NSString).pathExtension
            if newExt.isEmpty {
                trimmed = (trimmed as NSString).appendingPathExtension(oldExt) ?? trimmed
            } else if newExt.caseInsensitiveCompare(oldExt) != .orderedSame {
                let stem = (trimmed as NSString).deletingPathExtension
                trimmed = (stem as NSString).appendingPathExtension(oldExt) ?? trimmed
            }
        }

        guard var job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        guard let folder = jobFolderURL(job) else { throw LibraryError.noLibrary }
        let root = folder.appendingPathComponent(slot.folderName, isDirectory: true)
        guard let source = SlotPath.appending(oldRelative, to: root) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        let isFolder = isDirectory(source)
        guard fileManager.fileExists(atPath: source.path) else { throw LibraryError.missingFile }

        // New relative path: replace the last component for a file, or the folder segment.
        let parent = (oldRelative as NSString).deletingLastPathComponent
        let newRelative = parent.isEmpty ? trimmed : parent + "/" + trimmed
        guard let destination = SlotPath.appending(newRelative, to: root) else {
            throw LibraryError.message("路径不能超出这个位置")
        }
        if newRelative != oldRelative && fileManager.fileExists(atPath: destination.path) {
            throw LibraryError.message("这里已经有同名文件或文件夹")
        }

        var changedAssets: [(index: Int, old: String, new: String)] = []
        if isFolder {
            let prefix = oldRelative + "/"
            for index in job.assets.indices where job.assets[index].slot == slot
                && job.assets[index].fileName.hasPrefix(prefix) {
                let suffix = String(job.assets[index].fileName.dropFirst(prefix.count))
                changedAssets.append((index, job.assets[index].fileName, newRelative + "/" + suffix))
            }
        } else if let index = job.assets.firstIndex(where: { $0.slot == slot && $0.fileName == oldRelative }) {
            changedAssets.append((index, oldRelative, newRelative))
        }
        guard !changedAssets.isEmpty else { throw LibraryError.message("找不到这个文件") }

        if newRelative != oldRelative {
            try fileManager.moveItem(at: source, to: destination)
        }
        for change in changedAssets {
            job.assets[change.index].fileName = change.new
        }
        do {
            try save(job)
        } catch {
            if newRelative != oldRelative { try? fileManager.moveItem(at: destination, to: source) }
            throw error
        }
    }

    /// Extracts an already-stored .zip in place: files are imported into the same slot,
    /// keeping subfolder paths. Files whose bytes already exist in the library are
    /// skipped so extracting twice never creates duplicates.
    @discardableResult
    func unzipAsset(jobID: UUID, assetID: UUID, password: String? = nil) throws -> Int {
        guard let job = jobs.first(where: { $0.id == jobID }),
              let asset = job.assets.first(where: { $0.id == assetID }) else {
            throw LibraryError.jobNotFound
        }
        guard let archiveURL = assetURL(asset: asset, job: job),
              FileKind.isArchive(archiveURL) else {
            throw LibraryError.message("只有压缩包可以解压")
        }
        guard fileManager.fileExists(atPath: archiveURL.path) else { throw LibraryError.missingFile }

        let collected = try withAccess(to: archiveURL) {
            DropContents.collect(url: archiveURL, password: password)
        }
        defer { collected.cleanup() }
        if collected.passwordRequired { throw LibraryError.passwordRequired }
        guard collected.warnings.isEmpty || !collected.files.isEmpty else {
            throw LibraryError.message(collected.warnings.joined(separator: "；"))
        }
        guard !collected.files.isEmpty else { throw LibraryError.message("压缩包里没有可放入的文件") }

        var imported = 0
        let existingHashes = Set(
            (jobs.first(where: { $0.id == jobID })?.assets ?? [])
                .map(\.sha256)
                .filter { !$0.isEmpty }
                .map { $0.lowercased() }
        )
        for file in collected.files {
            guard SlotPath.normalize(file.relativePath) != nil else { continue }
            // Duplicate review is per this job. Another job having the same bytes
            // must not skip a file the user is extracting here.
            let digest = try? ContentHash.sha256Hex(file: file.sourceURL)
            if let digest, !digest.isEmpty, existingHashes.contains(digest.lowercased()) { continue }
            if jobs.first(where: { $0.id == jobID })?.assets.contains(where: {
                $0.slot == asset.slot && $0.fileName == file.relativePath
            }) == true {
                continue
            }
            _ = try withAccess(to: file.sourceURL) {
                try importFile(
                    source: file.sourceURL,
                    jobID: jobID,
                    slot: asset.slot,
                    markDuplicateOf: nil,
                    relativePath: file.relativePath
                )
            }
            imported += 1
        }
        if imported > 0 {
            try? deleteAsset(jobID: jobID, assetID: assetID)
        }
        refreshPreflight()
        return imported
    }

    func deleteAsset(jobID: UUID, assetID: UUID) throws {
        guard let job = jobs.first(where: { $0.id == jobID }),
              let asset = job.assets.first(where: { $0.id == assetID }) else {
            throw LibraryError.jobNotFound
        }
        if let url = assetURL(asset: asset, job: job), fileManager.fileExists(atPath: url.path) {
            try fileManager.trashItem(at: url, resultingItemURL: nil)
        }
        try mutate(jobID) { job in
            job.assets.removeAll { $0.id == assetID }
        }
    }

    func reveal(jobID: UUID, assetID: UUID) {
        guard let url = locatedAsset(jobID: jobID, assetID: assetID) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func open(jobID: UUID, assetID: UUID) {
        guard let url = locatedAsset(jobID: jobID, assetID: assetID) else { return }
        NSWorkspace.shared.open(url)
    }

    func assetURL(asset: JobAsset, job: Job) -> URL? {
        storedItemURL(job: job, slot: asset.slot, relativePath: asset.fileName)
    }

    func slotRootURL(job: Job, slot: Slot) -> URL? {
        guard let folder = jobFolderURL(job) else { return nil }
        return folder.appendingPathComponent(slot.folderName, isDirectory: true)
    }

    /// Creates a real folder on disk. It shows up in the browser via the directory snapshot.
    func createFolder(jobID: UUID, slot: Slot, parentPath: String, name: String) throws {
        guard let job = jobs.first(where: { $0.id == jobID }),
              let root = slotRootURL(job: job, slot: slot) else { throw LibraryError.jobNotFound }
        guard let clean = SlotPath.normalize(name), !clean.contains("/") else {
            throw LibraryError.message("文件夹名称不合法")
        }
        let parent = parentPath.isEmpty ? root : root.appendingPathComponent(parentPath, isDirectory: true)
        let destination = parent.appendingPathComponent(clean, isDirectory: true)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw LibraryError.message("已经有同名文件夹")
        }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        try mutate(jobID) { _ = $0 } // refresh modifiedAt so the file browser reloads
    }

    /// Creates a real, openable Word / Excel / PDF document and registers it as an asset.
    func createDocument(jobID: UUID, slot: Slot, parentPath: String, name: String, kind: NewDocumentKind) throws {
        guard let job = jobs.first(where: { $0.id == jobID }),
              let root = slotRootURL(job: job, slot: slot) else { throw LibraryError.jobNotFound }
        guard let clean = SlotPath.normalize(name), !clean.contains("/") else {
            throw LibraryError.message("文件名称不合法")
        }
        let parent = parentPath.isEmpty ? root : root.appendingPathComponent(parentPath, isDirectory: true)
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let destination = parent.appendingPathComponent(clean)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw LibraryError.message("已经有同名文件")
        }
        let data = try templateData(for: kind)
        try data.write(to: destination)
        let relative = parentPath.isEmpty ? clean : parentPath + "/" + clean
        let asset = JobAsset(
            id: UUID(), slot: slot, fileName: relative,
            sha256: (try? ContentHash.sha256Hex(file: destination)) ?? "",
            byteCount: Int64(data.count), addedAt: Date(),
            isDuplicate: false, duplicateOfJobID: nil, duplicateOfAssetID: nil
        )
        try mutate(jobID) { $0.assets.append(asset) }
    }

    private func templateData(for kind: NewDocumentKind) throws -> Data {
        if kind == .pdf { return minimalPDFData() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrepressDeskTemplate-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }

        let files: [String: String]
        if kind == .word {
            files = [
                "[Content_Types].xml": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/></Types>",
                "_rels/.rels": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>",
                "word/document.xml": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body><w:p/></w:body></w:document>"
            ]
        } else {
            files = [
                "[Content_Types].xml": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/></Types>",
                "_rels/.rels": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>",
                "xl/workbook.xml": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets><sheet name=\"Sheet1\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>",
                "xl/_rels/workbook.xml.rels": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/></Relationships>",
                "xl/worksheets/sheet1.xml": "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData/></worksheet>"
            ]
        }
        for (relative, text) in files {
            let url = folder.appendingPathComponent(relative)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let ext = kind == .word ? "docx" : "xlsx"
        let zip = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrepressDeskTemplate-\(UUID().uuidString).\(ext)")
        defer { try? fileManager.removeItem(at: zip) }
        try DropContents.makeZip(from: folder, to: zip)
        return try Data(contentsOf: zip)
    }

    /// One blank A4 page with a valid xref table.
    private func minimalPDFData() -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R >>",
            "<< /Length 0 >>\nstream\n\nendstream"
        ]
        var text = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(text.utf8.count)
            text += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let start = text.utf8.count
        text += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { text += String(format: "%010d 00000 n \n", offset) }
        text += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        return Data(text.utf8)
    }

    func storedItemURL(job: Job, slot: Slot, relativePath: String) -> URL? {
        guard let folder = jobFolderURL(job) else { return nil }
        let root = folder.appendingPathComponent(slot.folderName, isDirectory: true)
        return SlotPath.appending(relativePath, to: root)
    }

    func revealStored(job: Job, slot: Slot, relativePath: String) {
        guard let url = storedItemURL(job: job, slot: slot, relativePath: relativePath) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openStored(job: Job, slot: Slot, relativePath: String) {
        guard let url = storedItemURL(job: job, slot: slot, relativePath: relativePath) else { return }
        NSWorkspace.shared.open(url)
    }

    /// A drop that points at a file already stored in this job should move, not copy.
    func libraryHit(for url: URL, in job: Job) -> LibraryHit? {
        guard let jobFolder = jobFolderURL(job) else { return nil }
        let path = canonicalPath(url)
        let root = canonicalPath(jobFolder)
        guard path == root || path.hasPrefix(root + "/") else { return nil }

        for asset in job.assets {
            guard let assetURL = assetURL(asset: asset, job: job) else { continue }
            if canonicalPath(assetURL) == path {
                return .file(slot: asset.slot, assetID: asset.id)
            }
        }

        for slot in Slot.allCases {
            let slotRoot = jobFolder.appendingPathComponent(slot.folderName, isDirectory: true)
            let prefix = canonicalPath(slotRoot) + "/"
            guard path.hasPrefix(prefix) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard SlotPath.normalize(relative) != nil else { continue }
            let childPrefix = relative + "/"
            if job.assets.contains(where: { $0.slot == slot && $0.fileName.hasPrefix(childPrefix) }) {
                return .folder(slot: slot, relativePath: relative)
            }
        }
        return .insideLibrary
    }

    // MARK: - Links, waivers, completion

    @discardableResult
    func addLink(jobID: UUID, title: String, urlString: String, note: String) throws -> JobLink {
        let link = JobLink(id: UUID(), title: title, urlString: urlString, note: note)
        try mutate(jobID) { job in
            job.links.append(link)
        }
        return link
    }

    func deleteLink(jobID: UUID, linkID: UUID) throws {
        try mutate(jobID) { job in
            job.links.removeAll { $0.id == linkID }
        }
    }

    func openLink(_ link: JobLink) {
        var raw = link.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if !raw.contains("://") {
            raw = "https://" + raw
        }
        guard let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    func setRush(jobID: UUID, isRush: Bool) throws {
        try mutate(jobID) { job in
            job.isRush = isRush
        }
    }

    /// Trashes the selection in one pass. Folders take their subtree with them.
    /// Each file is recorded so ⌘Z can put it back from the Trash when it is still there.
    func deleteSelection(jobID: UUID, slot: Slot, assetIDs: [UUID], folders: [String]) throws {
        guard var job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        let folders = folders.compactMap { SlotPath.normalize($0) }
        var remove = Set(assetIDs)
        for folder in folders {
            let prefix = folder + "/"
            for asset in job.assets where asset.slot == slot && asset.fileName.hasPrefix(prefix) {
                remove.insert(asset.id)
            }
        }
        guard !remove.isEmpty else { return }

        var trashed = Set<UUID>()
        var undoItems: [(asset: JobAsset, trashURL: URL, originalURL: URL)] = []
        var failure: Error?
        for id in remove {
            guard let asset = job.assets.first(where: { $0.id == id }) else { continue }
            if let url = assetURL(asset: asset, job: job), fileManager.fileExists(atPath: url.path) {
                do {
                    var resulting: NSURL?
                    try fileManager.trashItem(at: url, resultingItemURL: &resulting)
                    trashed.insert(id)
                    if let trashURL = resulting as URL? {
                        undoItems.append((asset, trashURL, url))
                    }
                } catch {
                    failure = error
                }
            } else {
                trashed.insert(id)
            }
        }
        for folder in folders {
            if let url = storedItemURL(job: job, slot: slot, relativePath: folder),
               fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
        job.assets.removeAll { trashed.contains($0.id) }
        try save(job)
        if !undoItems.isEmpty {
            undoRemoval = RemovalUndo(jobID: jobID, restored: undoItems)
        }
        refreshPreflight()
        if let failure { throw failure }
    }

    var canUndoRemoval: Bool { undoRemoval != nil }

    func undoLastRemoval() throws {
        guard let undo = undoRemoval else { return }
        guard var job = jobs.first(where: { $0.id == undo.jobID }) else {
            undoRemoval = nil
            throw LibraryError.jobNotFound
        }
        for item in undo.restored {
            let parent = item.originalURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: item.trashURL.path) {
                if fileManager.fileExists(atPath: item.originalURL.path) {
                    try fileManager.removeItem(at: item.originalURL)
                }
                try fileManager.moveItem(at: item.trashURL, to: item.originalURL)
            }
            if fileManager.fileExists(atPath: item.originalURL.path),
               !job.assets.contains(where: { $0.id == item.asset.id }) {
                job.assets.append(item.asset)
            }
        }
        try save(job)
        undoRemoval = nil
        refreshPreflight()
    }

    func beginActivity(_ message: String, progress: Double? = nil) {
        activityMessage = message
        activityProgress = progress
    }

    func endActivity() {
        activityMessage = nil
        activityProgress = nil
    }

    /// UI path: hash newly found files off the main thread so large PDFs do not freeze the window.
    func resyncFromDiskInBackground() async {
        guard !isResyncing else { return }
        isResyncing = true
        beginActivity("正在扫描磁盘…")
        defer {
            isResyncing = false
            endActivity()
        }
        _ = await hashMissingAssetsOffMain()
        _ = resyncFromDisk()
    }

    private func hashMissingAssetsOffMain() async -> Void {
        guard let libraryURL else { return }
        var pending: [(jobID: UUID, slot: Slot, name: String, url: URL)] = []
        for job in jobs {
            let folder = url(relativePath: job.relativePath, in: libraryURL)
            for slot in Slot.allCases {
                let slotURL = folder.appendingPathComponent(slot.folderName, isDirectory: true)
                let onDisk = Self.relativeFiles(in: slotURL, fileManager: fileManager)
                let known = Set(job.assets.filter { $0.slot == slot }.map(\.fileName))
                for name in onDisk where !known.contains(name) {
                    let fileURL = SlotPath.appending(name, to: slotURL) ?? slotURL.appendingPathComponent(name)
                    pending.append((job.id, slot, name, fileURL))
                }
            }
        }
        guard !pending.isEmpty else { return }
        beginActivity("正在核对新文件…", progress: 0)
        var hashed: [String: (String, Int64)] = [:]
        let total = Double(pending.count)
        for (index, item) in pending.enumerated() {
            let url = item.url
            let result = await Task.detached(priority: .utility) { () -> (String, Int64) in
                let hash = (try? ContentHash.sha256Hex(file: url)) ?? ""
                let values = try? url.resourceValues(forKeys: [.fileSizeKey])
                return (hash, Int64(values?.fileSize ?? 0))
            }.value
            hashed[item.url.path] = result
            activityProgress = Double(index + 1) / total
        }
        precomputedHashes = hashed
    }

    func requestFocusCustomer() {
        focusCustomerRequest += 1
    }

    func setCompleted(jobID: UUID, completed: Bool) throws {
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        if completed, !job.gaps.isEmpty {
            throw LibraryError.incomplete(job.gapSummary)
        }
        try mutate(jobID) { job in
            if completed {
                if job.completedAt == nil {
                    job.completedAt = Date()
                }
            } else {
                job.completedAt = nil
            }
        }
    }

    /// Fills a blank title from a dropped file name. Returns false when this file has no usable name and the title is still empty.
    @discardableResult
    func fillEmptyTitle(jobID: UUID, fromFileName fileName: String) throws -> Bool {
        guard var job = jobs.first(where: { $0.id == jobID }) else { return true }
        if !job.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        let base = Self.titleBase(fromFileName: fileName)
        guard !base.isEmpty else { return false }
        job.title = base
        try save(job)
        return true
    }

    /// The field prompt "单号" is not an order number.
    static func storedOrderNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "单号" { return "" }
        return trimmed
    }

    static func titleBase(fromFileName fileName: String) -> String {
        let cleaned = (fileName as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        let base = (cleaned as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." {
            return cleaned
        }
        return base
    }

    func setWaiver(jobID: UUID, dieLine: Bool?, process: Bool?) throws {
        try mutate(jobID) { job in
            if let dieLine { job.waiveDieLine = dieLine }
            if let process { job.waiveProcess = process }
        }
    }

    // MARK: - Suggestions

    func suggestSlot(forFileName fileName: String) -> Slot {
        if containsKeyword(fileName, slotRules.dieLine) { return .dieLine }
        if containsKeyword(fileName, slotRules.process) { return .process }
        if containsKeyword(fileName, slotRules.output) { return .output }
        if containsKeyword(fileName, slotRules.workOrder) { return .workOrder }
        return .incoming
    }

    func suggestJob(forFileName fileName: String) -> Job? {
        let orderMatches = jobs.filter { job in
            let order = job.orderNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !order.isEmpty else { return false }
            return fileName.range(of: order, options: .caseInsensitive) != nil
        }
        if let match = mostRecent(orderMatches) { return match }

        // Customer-name matching is only used when exactly one unfinished job has that
        // customer and the name is long enough to be distinctive.
        let customerMatches = jobs.filter { job in
            guard job.completedAt == nil else { return false }
            let customer = job.customer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard customer.count >= 3 else { return false }
            return fileName.range(of: customer, options: .caseInsensitive) != nil
        }
        let uniqueCustomers = Set(customerMatches.map { $0.customer.trimmingCharacters(in: .whitespacesAndNewlines) })
        guard uniqueCustomers.count == 1, customerMatches.count == 1 else { return nil }
        return customerMatches.first
    }

    func findByHash(_ sha256: String) -> (job: Job, asset: JobAsset)? {
        let needle = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        for job in jobs.sorted(by: { $0.createdAt > $1.createdAt }) {
            if let asset = job.assets.first(where: {
                let hash = $0.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !hash.isEmpty && hash == needle
            }) {
                return (job, asset)
            }
        }
        return nil
    }

    func sameNameDifferentContent(fileName: String, sha256: String) -> Bool {
        let full = fileName.lowercased()
        let leaf = (fileName as NSString).lastPathComponent.lowercased()
        let digest = sha256.lowercased()
        guard !leaf.isEmpty else { return false }
        for job in jobs {
            for asset in job.assets {
                let assetFull = asset.fileName.lowercased()
                let assetLeaf = (asset.fileName as NSString).lastPathComponent.lowercased()
                let sameName = assetFull == full || assetLeaf == leaf
                if sameName && asset.sha256.lowercased() != digest {
                    return true
                }
            }
        }
        return false
    }

    func updateSlotRules(_ rules: SlotRules) {
        slotRules = rules
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Keys.rules)
        }
    }

    func resetSlotRules() {
        updateSlotRules(.default)
    }

    func updateDefaultCustomer(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        defaultCustomer = name.isEmpty ? JobDefaults.customer : name
        UserDefaults.standard.set(defaultCustomer, forKey: Keys.defaultCustomer)
    }

    func printSpec(for customer: String) -> PrintSpec {
        let key = customer.trimmingCharacters(in: .whitespacesAndNewlines)
        return printSpecs[key] ?? .default
    }

    func updatePrintSpec(_ spec: PrintSpec, for customer: String) {
        let key = customer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        printSpecs[key] = spec
        persistPrintSpecs()
    }

    func resetPrintSpec(for customer: String) {
        let key = customer.trimmingCharacters(in: .whitespacesAndNewlines)
        printSpecs.removeValue(forKey: key)
        persistPrintSpecs()
    }

    private func persistPrintSpecs() {
        guard let data = try? JSONEncoder().encode(printSpecs) else { return }
        UserDefaults.standard.set(data, forKey: Keys.printSpecs)
    }

    // MARK: - Preflight cache

    /// Flags for the issues found on a job's PDFs, used by the 告警 sidebar and list badge.
    func preflightFlags(for job: Job) -> Set<PreflightFlag> {
        var flags: Set<PreflightFlag> = []
        for asset in job.assets where PDFPreflight.isPDF(fileName: asset.fileName) {
            guard let issues = preflightCache[asset.sha256] else { continue }
            for issue in issues {
                switch issue.severity {
                case .error: flags.insert(.error)
                case .warning: flags.insert(.warning)
                case .info: break
                }
                if issue.title.contains("RGB") { flags.insert(.rgb) }
                if issue.title.contains("字体") { flags.insert(.font) }
                if issue.title.contains("出血") { flags.insert(.bleed) }
                if issue.title.contains("分辨率") { flags.insert(.lowRes) }
            }
        }
        return flags
    }

    func hasPreflightIssues(_ job: Job) -> Bool {
        preflightFlags(for: job).contains(.error) || preflightFlags(for: job).contains(.warning)
    }

    func preflightIssueText(for job: Job) -> String {
        var lines: [String] = []
        for asset in job.assets where PDFPreflight.isPDF(fileName: asset.fileName) {
            if let issues = preflightCache[asset.sha256] {
                lines.append(contentsOf: issues.map(\.title))
            }
        }
        return lines.joined(separator: "、")
    }

    /// Scans PDF assets that are not cached yet, off the main thread. Results are keyed
    /// by sha256, so a re-scan after a file change naturally recomputes only new content.
    func refreshPreflight(force: Bool = false) {
        guard libraryURL != nil else { return }
        typealias Work = (key: String, url: URL, spec: PrintSpec)
        var pending: [Work] = []
        for job in jobs {
            let spec = printSpec(for: job.customer)
            for asset in job.assets where PDFPreflight.isPDF(fileName: asset.fileName) {
                if !force && preflightCache[asset.sha256] != nil { continue }
                guard let url = storedItemURL(job: job, slot: asset.slot, relativePath: asset.fileName),
                      fileManager.fileExists(atPath: url.path) else { continue }
                pending.append((asset.sha256, url, spec))
            }
        }
        guard !pending.isEmpty else { return }
        let checks = preflightChecks
        Task.detached(priority: .utility) {
            var results: [String: [PreflightIssue]] = [:]
            for work in pending {
                results[work.key] = PDFPreflight.check(file: work.url, spec: work.spec, checks: checks)
            }
            await MainActor.run {
                for (key, issues) in results {
                    self.preflightCache[key] = issues
                }
                self.objectWillChange.send()
            }
        }
    }

    func updateReminder(enabled: Bool, hour: Int, minute: Int) {
        dailyReminderEnabled = enabled
        reminderHour = min(23, max(0, hour))
        reminderMinute = min(59, max(0, minute))
        let defaults = UserDefaults.standard
        defaults.set(dailyReminderEnabled, forKey: Keys.reminderEnabled)
        defaults.set(reminderHour, forKey: Keys.reminderHour)
        defaults.set(reminderMinute, forKey: Keys.reminderMinute)
        scheduleReminder()
    }

    // MARK: - Self-check

    func runSelfCheck() throws {
        let savedURL = libraryURL
        let savedJobs = jobs
        let savedSelection = selectedJobID
        let savedError = loadError
        let savedRules = slotRules
        let savedPersist = persistsLibraryChoice
        let savedNotify = updatesNotifications
        let savedDefaultCustomer = defaultCustomer
        let defaultsSnapshot = snapshotDefaults()

        persistsLibraryChoice = false
        updatesNotifications = false
        slotRules = .default
        defaultCustomer = JobDefaults.customer

        let tempRoot = fileManager.temporaryDirectory
            .appendingPathComponent("PrepressDeskSelfCheck-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempRoot)
            restoreDefaults(defaultsSnapshot)
            persistsLibraryChoice = savedPersist
            updatesNotifications = savedNotify
            libraryURL = savedURL
            jobs = savedJobs
            selectedJobID = savedSelection
            loadError = savedError
            slotRules = savedRules
            defaultCustomer = savedDefaultCustomer
            if let savedURL {
                beginSecurityScope(savedURL)
            } else if scopeStarted, let scopedURL {
                scopedURL.stopAccessingSecurityScopedResource()
                scopeStarted = false
                self.scopedURL = nil
            }
        }

        let library = tempRoot.appendingPathComponent("库", isDirectory: true)
        try fileManager.createDirectory(at: library, withIntermediateDirectories: true)
        useLibrary(at: library)

        let job = try createJob(customer: "测试客户", orderNumber: "2026-001", title: "包装盒", dueDate: nil)
        let folder = url(relativePath: job.relativePath, in: library)
        for slot in Slot.allCases {
            let slotFolder = folder.appendingPathComponent(slot.folderName, isDirectory: true)
            try require(fileManager.fileExists(atPath: slotFolder.path), "缺少文件夹 \(slot.folderName)")
        }

        let sources = tempRoot.appendingPathComponent("sources", isDirectory: true)
        try fileManager.createDirectory(at: sources, withIntermediateDirectories: true)
        let payload = Data("prepress-self-check-v1".utf8)
        let file1 = sources.appendingPathComponent("one.txt")
        let file2 = sources.appendingPathComponent("two.txt")
        try payload.write(to: file1)
        try payload.write(to: file2)

        let first = try importFile(source: file1, jobID: job.id, slot: .incoming, markDuplicateOf: nil)
        try require(fileManager.fileExists(atPath: file1.path), "原文件不应被移走")
        try require(first.isDuplicate == false, "第一份文件不应标记为重复")
        let hash = try ContentHash.sha256Hex(file: file2)
        guard let found = findByHash(hash) else {
            throw SelfCheckFailure(message: "findByHash 没有找到刚放入的文件")
        }
        try require(found.job.id == job.id && found.asset.id == first.id, "findByHash 指向了错误的文件")

        let second = try importFile(
            source: file2,
            jobID: job.id,
            slot: .incoming,
            markDuplicateOf: (jobID: job.id, assetID: first.id)
        )
        try require(second.isDuplicate, "第二份文件应标记为重复")
        try require(second.duplicateOfJobID == job.id && second.duplicateOfAssetID == first.id, "重复指向不正确")

        let afterIncoming = try requireJob(job.id)
        try require(
            afterIncoming.gaps.map(\.rawValue) == ["dieLine", "process", "output"],
            "缺口应为缺刀线、缺工艺、缺输出，实际 \(afterIncoming.gapSummary)"
        )
        try require(!afterIncoming.gaps.contains(.incoming), "不应缺来稿")
        try require(
            !afterIncoming.gapSummary.contains("回传") && !afterIncoming.gapSummary.contains("同事"),
            "回传不应再算缺口"
        )

        let dieFile = sources.appendingPathComponent("包装盒刀线.pdf")
        try Data("die-line".utf8).write(to: dieFile)
        try require(suggestSlot(forFileName: dieFile.lastPathComponent) == .dieLine, "含「刀线」的文件应归到刀线")
        _ = try importFile(source: dieFile, jobID: job.id, slot: .dieLine, markDuplicateOf: nil)

        try setWaiver(jobID: job.id, dieLine: nil, process: true)
        let waived = try requireJob(job.id)
        try require(waived.waiveProcess && !waived.waiveDieLine, "工艺豁免没有按预期写入")
        try require(
            waived.gaps.map(\.rawValue) == ["output"],
            "豁免工艺后不应再缺工艺，实际 \(waived.gapSummary)"
        )
        try require(!waived.gapSummary.contains("缺工艺"), "缺工艺不应出现在豁免之后")

        let outputFile = sources.appendingPathComponent("final.pdf")
        try Data("output".utf8).write(to: outputFile)
        _ = try importFile(source: outputFile, jobID: job.id, slot: .output, markDuplicateOf: nil)

        try fillEmptyTitle(jobID: job.id, fromFileName: "不要改名.pdf")
        let keptTitle = try requireJob(job.id)
        try require(keptTitle.title == "包装盒", "已经写过的标题不应被文件名盖掉")

        let finished = try requireJob(job.id)
        try require(finished.gaps.isEmpty, "文件齐了不应再有缺口：\(finished.gapSummary)")
        try require(finished.assets.count == 4, "应有 4 个文件，实际 \(finished.assets.count)")
        try require(finished.completedAt == nil, "未点完成时不应写成已完成")
        try require(incompleteJobs.contains { $0.id == job.id }, "没点完成的工单应留在待完成")
        try require(todayJobs.contains { $0.id == job.id }, "今天新建的未完成工单应出现在今天")

        try setCompleted(jobID: job.id, completed: true)
        let marked = try requireJob(job.id)
        try require(marked.completedAt != nil, "完成时间没有写入")
        try require(marked.assets.count == 4, "完成后不应删除文件")
        try require(!incompleteJobs.contains { $0.id == job.id }, "完成后应离开待完成")
        try require(todayJobs.contains { $0.id == job.id }, "今天完成的工单仍应留在今天")

        let jsonURL = folder.appendingPathComponent("job.json")
        let data = try Data(contentsOf: jsonURL)
        let text = String(decoding: data, as: UTF8.self)
        try require(text.contains("\n"), "job.json 应该是分行的")
        try require(text.contains("completedAt"), "job.json 应写下完成时间")
        let decoded = try Self.makeDecoder().decode(Job.self, from: data)
        try require(decoded.customer == "测试客户", "job.json 里的客户不对")
        try require(decoded.orderNumber == "2026-001" && decoded.title == "包装盒", "job.json 里的单号或标题不对")
        try require(decoded.assets.count == 4, "job.json 没有写下全部文件")
        try require(decoded.completedAt != nil, "job.json 里的完成时间没有读回来")

        reload()
        let reloaded = try requireJob(job.id)
        try require(reloaded.completedAt != nil, "重新打开后完成状态丢了")
        try require(!incompleteJobs.contains { $0.id == job.id }, "重新打开后已完成工单不应回到待完成")

        try setCompleted(jobID: job.id, completed: false)
        let reopened = try requireJob(job.id)
        try require(reopened.completedAt == nil, "标记未完成没有清掉完成时间")
        try require(incompleteJobs.contains { $0.id == job.id }, "标记未完成后应回到待完成")
        try require(todayJobs.contains { $0.id == job.id }, "标记未完成后今天新建的工单应回到今天")

        let legacyJSON = """
        {
          "id": "\(UUID().uuidString)",
          "customer": "旧客户",
          "orderNumber": "OLD-1",
          "title": "旧标题",
          "createdAt": "2024-01-01T00:00:00Z",
          "note": "",
          "relativePath": "旧客户/OLD-1-旧标题",
          "waiveDieLine": false,
          "waiveProcess": false,
          "clientSentAt": "2024-05-01T08:00:00Z",
          "clientNote": "已发",
          "colleagueSentAt": "2024-05-01T09:00:00Z",
          "colleagueNote": "",
          "links": [],
          "assets": []
        }
        """
        let legacy = try Self.makeDecoder().decode(Job.self, from: Data(legacyJSON.utf8))
        try require(legacy.completedAt == nil, "旧 job.json 没有完成时间时应视为未完成")
        try require(!legacy.isRush, "旧 job.json 没有加急时应为否")
        try require(legacy.quantity.isEmpty && legacy.material.isEmpty, "旧 job.json 没有数量和材质时应为空")
        try require(legacy.clientSentAt != nil && legacy.colleagueSentAt != nil, "旧工单里的回传时间应仍能读取")
        try require(
            legacy.gaps.map(\.rawValue) == ["incoming", "dieLine", "process", "output"],
            "回传不应算进缺口，实际 \(legacy.gapSummary)"
        )
        try require(
            !legacy.gapSummary.contains("回传") && !legacy.gapSummary.contains("同事"),
            "回传状态不应出现在缺口提示里"
        )

        var blank = try requireJob(job.id)
        blank.id = UUID()
        blank.title = ""
        blank.orderNumber = "空标题"
        blank.assets = []
        blank.links = []
        blank.completedAt = nil
        blank.clientSentAt = nil
        blank.colleagueSentAt = nil
        blank.clientNote = ""
        blank.colleagueNote = ""
        blank.note = ""
        blank.dueDate = nil
        blank.waiveDieLine = false
        blank.waiveProcess = false
        blank.relativePath = "测试客户/空标题-占位"
        blank.createdAt = Date()
        try ensureSlotFolders(for: blank, libraryURL: library)
        try writeJobFile(blank, libraryURL: library)
        reload()
        let loadedBlank = try requireJob(blank.id)
        try require(loadedBlank.title.isEmpty, "应能读入空标题")
        try require(loadedBlank.completedAt == nil, "空标题工单不应自己变成已完成")
        let filled = try fillEmptyTitle(jobID: blank.id, fromFileName: "首个来稿.pdf")
        try require(filled, "空标题应能用来稿文件名补上")
        let named = try requireJob(blank.id)
        try require(named.title == "首个来稿", "空标题应改成第一个文件名，实际 \(named.title)")
        _ = try fillEmptyTitle(jobID: blank.id, fromFileName: "另一个.ai")
        let stillNamed = try requireJob(blank.id)
        try require(stillNamed.title == "首个来稿", "已保存的标题不应被后来的文件盖掉")

        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.timeZone = TimeZone.current
        let sampleDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 16, minute: 45))
        try require(
            FileDateText.string(from: sampleDate) == "2026年12月16日 16:45",
            "日期格式应为 2026年12月16日 16:45，实际 \(FileDateText.string(from: sampleDate))"
        )
        try require(FileDateText.string(from: nil) == "—", "缺少日期时应显示 —")

        try require(SlotPath.normalize("客户包/刀模/a.ai") == "客户包/刀模/a.ai", "相对路径应原样保留")
        try require(SlotPath.normalize("../a.ai") == nil, "应拒绝 ..")
        try require(SlotPath.normalize("/tmp/a.ai") == nil, "应拒绝绝对路径")
        try require(SlotPath.normalize("a/../../b") == nil, "应拒绝跳出工单位置的路径")
        try require(LibraryStore.titleBase(fromFileName: "客户包/刀模/盒型.ai") == "盒型", "标题应取文件名而不是文件夹")

        let escapeFile = sources.appendingPathComponent("escape.txt")
        try Data("nope".utf8).write(to: escapeFile)
        var rejectedEscape = false
        do {
            _ = try importFile(
                source: escapeFile,
                jobID: job.id,
                slot: .incoming,
                markDuplicateOf: nil,
                relativePath: "../escape.txt"
            )
        } catch {
            rejectedEscape = true
            try require(
                !error.localizedDescription.contains("请拖入文件，不要拖入文件夹"),
                "不应再使用旧的文件夹拒绝文案"
            )
        }
        try require(rejectedEscape, "越界路径应被拒绝")

        let badZip = tempRoot.appendingPathComponent("坏.zip")
        try Data("not-a-zip".utf8).write(to: badZip)
        let failedZip = DropContents.collect(url: badZip)
        defer { failedZip.cleanup() }
        try require(
            failedZip.files.count == 1 && failedZip.files[0].relativePath == "坏.zip",
            "解压失败时应改存压缩包本身，实际 \(failedZip.files.map(\.relativePath))"
        )
        try require(!failedZip.warnings.isEmpty, "解压失败应有错误提示")

        let hiddenRoot = tempRoot.appendingPathComponent("含隐藏", isDirectory: true)
        try fileManager.createDirectory(at: hiddenRoot, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: hiddenRoot.appendingPathComponent(".secret"))
        try Data("visible".utf8).write(to: hiddenRoot.appendingPathComponent("可见.txt"))
        let hiddenDrop = DropContents.collect(url: hiddenRoot)
        try require(hiddenDrop.files.count == 1, "隐藏文件不应入库，实际 \(hiddenDrop.files.map(\.relativePath))")
        try require(
            hiddenDrop.files[0].relativePath == "含隐藏/可见.txt",
            "可见文件应保留文件夹相对路径，实际 \(hiddenDrop.files.first?.relativePath ?? "")"
        )

        let nestedRoot = tempRoot.appendingPathComponent("客户包", isDirectory: true)
        let dieDir = nestedRoot.appendingPathComponent("刀模", isDirectory: true)
        try fileManager.createDirectory(at: dieDir, withIntermediateDirectories: true)
        let nestedFile = dieDir.appendingPathComponent("盒型.ai")
        try Data("nested-die".utf8).write(to: nestedFile)
        try Data("note".utf8).write(to: nestedRoot.appendingPathComponent("旁注.txt"))

        let folderJob = try makeEmptyTitleJob(order: "文件夹", folderName: "文件夹-占位", like: job, library: library)
        let folderSession = ImportSession()
        let folderNeedsReview = folderSession.stage(
            urls: [nestedRoot],
            preferredJobID: folderJob.id,
            preferredSlot: .incoming,
            store: self
        )
        try require(
            !folderNeedsReview,
            "没有重复的文件夹应直接放入：\(folderSession.errorMessage ?? "需要确认")"
        )
        let folderImported = try requireJob(folderJob.id)
        try require(
            folderImported.assets.contains { $0.fileName == "客户包/刀模/盒型.ai" && $0.slot == .incoming },
            "应保留相对路径 客户包/刀模/盒型.ai，实际 \(folderImported.assets.map(\.fileName))"
        )
        try require(
            folderImported.assets.contains { $0.fileName == "客户包/旁注.txt" && $0.slot == .incoming },
            "文件夹里的每个文件都应单独入库"
        )
        try require(!folderImported.assets.contains { $0.fileName == "客户包" }, "文件夹本身不应成为一条记录")
        try require(folderImported.title != "客户包", "空标题不应使用文件夹名，实际 \(folderImported.title)")
        try require(
            folderImported.title == "盒型" || folderImported.title == "旁注",
            "空标题应使用文件夹里的文件名，实际 \(folderImported.title)"
        )
        try require(fileManager.fileExists(atPath: nestedFile.path), "原文件夹不应被移走")
        guard let nestedAsset = folderImported.assets.first(where: { $0.fileName == "客户包/刀模/盒型.ai" }),
              let nestedURL = assetURL(asset: nestedAsset, job: folderImported) else {
            throw SelfCheckFailure(message: "找不到嵌套文件的磁盘位置")
        }
        try require(fileManager.fileExists(atPath: nestedURL.path), "嵌套文件应复制到工单里")
        try require(
            nestedURL.path.contains("/来稿/客户包/刀模/盒型.ai"),
            "磁盘路径应保留子文件夹，实际 \(nestedURL.path)"
        )
        let flat = nestedURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("盒型.ai")
        try require(!fileManager.fileExists(atPath: flat.path), "不应把嵌套文件摊平到分支根目录")

        guard let nestedFolderURL = storedItemURL(job: folderImported, slot: .incoming, relativePath: "客户包/刀模") else {
            throw SelfCheckFailure(message: "找不到刀模文件夹")
        }
        let fileProvider = FileDrag.makeProvider(
            fileURL: nestedURL,
            internalToken: AssetDrag.fileToken(jobID: folderImported.id, assetID: nestedAsset.id)
        )
        try require(
            FileDrag.offersFile(fileProvider, fileURL: nestedURL),
            "拖出文件应注册文件 URL 或文件类型，实际 \(fileProvider.registeredTypeIdentifiers.joined(separator: ", "))"
        )
        try require(
            fileProvider.registeredTypeIdentifiers.contains(FileDrag.internalType),
            "拖出文件应带上工单内移动标记"
        )
        let folderProvider = FileDrag.makeProvider(
            fileURL: nestedFolderURL,
            internalToken: AssetDrag.folderToken(jobID: folderImported.id, slot: .incoming, relativePath: "客户包/刀模")
        )
        try require(
            FileDrag.offersFile(folderProvider, fileURL: nestedFolderURL),
            "拖出文件夹应注册文件 URL 或文件夹类型，实际 \(folderProvider.registeredTypeIdentifiers.joined(separator: ", "))"
        )
        guard case .file(let draggedJob, let draggedAsset) = AssetDrag.parse(AssetDrag.fileToken(jobID: folderImported.id, assetID: nestedAsset.id)) else {
            throw SelfCheckFailure(message: "文件拖动标记无法解析")
        }
        try require(draggedJob == folderImported.id && draggedAsset == nestedAsset.id, "文件拖动标记指向错误")
        guard case .folder(_, let draggedSlot, let draggedFolder) = AssetDrag.parse(
            AssetDrag.folderToken(jobID: folderImported.id, slot: .incoming, relativePath: "客户包/刀模")
        ) else {
            throw SelfCheckFailure(message: "文件夹拖动标记无法解析")
        }
        try require(draggedSlot == .incoming && draggedFolder == "客户包/刀模", "文件夹拖动标记指向错误")
        let encodedEscape = "..".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ".."
        try require(
            AssetDrag.parse("folder|\(folderImported.id.uuidString)|incoming|\(encodedEscape)") == nil,
            "越界文件夹标记应拒绝"
        )

        guard case .file(_, let hitAsset) = libraryHit(for: nestedURL, in: folderImported) else {
            throw SelfCheckFailure(message: "库内文件应识别为内部移动")
        }
        try require(hitAsset == nestedAsset.id, "内部移动应指向原来的文件")
        guard case .folder(let hitSlot, let hitFolder) = libraryHit(for: nestedFolderURL, in: folderImported) else {
            throw SelfCheckFailure(message: "库内文件夹应识别为整夹移动")
        }
        try require(hitSlot == .incoming && hitFolder == "客户包/刀模", "整夹移动的相对路径不对")
        try require(libraryHit(for: file1, in: folderImported) == nil, "库外文件不应当成内部移动")

        try moveFolder(jobID: folderImported.id, from: .incoming, relativeFolder: "客户包/刀模", to: .output)
        let movedFolderJob = try requireJob(folderImported.id)
        try require(
            movedFolderJob.assets.contains { $0.fileName == "客户包/刀模/盒型.ai" && $0.slot == .output },
            "子文件夹应整夹移动并保留相对路径，实际 \(movedFolderJob.assets.map { "\($0.slot.rawValue):\($0.fileName)" })"
        )
        try require(
            movedFolderJob.assets.contains { $0.fileName == "客户包/旁注.txt" && $0.slot == .incoming },
            "文件夹外的文件不应被一起移走"
        )
        try require(!fileManager.fileExists(atPath: nestedURL.path), "原位置的子文件夹应已移走")
        guard let movedAsset = movedFolderJob.assets.first(where: { $0.fileName == "客户包/刀模/盒型.ai" }),
              let movedURL = assetURL(asset: movedAsset, job: movedFolderJob) else {
            throw SelfCheckFailure(message: "移动后的文件找不到了")
        }
        try require(fileManager.fileExists(atPath: movedURL.path), "移动后的文件应在输出里")

        // Rename a file: both the stored relative path and the file on disk must update.
        try renameNode(
            jobID: folderImported.id,
            slot: .output,
            relativePath: "客户包/刀模/盒型.ai",
            newName: "盒型-改.ai"
        )
        let renamedFileJob = try requireJob(folderImported.id)
        try require(
            renamedFileJob.assets.contains { $0.fileName == "客户包/刀模/盒型-改.ai" && $0.slot == .output },
            "重命名后应更新相对路径，实际 \(renamedFileJob.assets.map(\.fileName))"
        )
        guard let renamedAsset = renamedFileJob.assets.first(where: { $0.fileName == "客户包/刀模/盒型-改.ai" }),
              let renamedURL = assetURL(asset: renamedAsset, job: renamedFileJob) else {
            throw SelfCheckFailure(message: "重命名后的文件找不到了")
        }
        try require(fileManager.fileExists(atPath: renamedURL.path), "重命名后磁盘文件应存在")
        try require(!fileManager.fileExists(atPath: movedURL.path), "重命名后原文件名应已不存在")
        try require(movedURL.path.contains("/输出/客户包/刀模/盒型.ai"), "移动后应保留子文件夹，实际 \(movedURL.path)")

        let zipSource = tempRoot.appendingPathComponent("zip-src", isDirectory: true)
        let zipInner = zipSource.appendingPathComponent("内层", isDirectory: true)
        try fileManager.createDirectory(at: zipInner, withIntermediateDirectories: true)
        try Data("zip-body".utf8).write(to: zipInner.appendingPathComponent("样张.pdf"))
        let zipFile = tempRoot.appendingPathComponent("客户压缩包.zip")
        try DropContents.makeZip(from: zipSource, to: zipFile)
        let zipJob = try makeEmptyTitleJob(order: "压缩包", folderName: "压缩包-占位", like: job, library: library)
        let zipSession = ImportSession()
        let zipNeedsReview = zipSession.stage(
            urls: [zipFile],
            preferredJobID: zipJob.id,
            preferredSlot: .incoming,
            store: self
        )
        try require(!zipNeedsReview, "能解开的压缩包应直接放入")
        let zipImported = try requireJob(zipJob.id)
        try require(
            zipImported.assets.contains { $0.fileName == "内层/样张.pdf" && $0.slot == .incoming },
            "解压后应保留压缩包内的文件夹，实际 \(zipImported.assets.map(\.fileName))"
        )
        try require(
            !zipImported.assets.contains { $0.fileName == "客户压缩包.zip" },
            "解压成功后不应再把压缩包当作来稿，实际 \(zipImported.assets.map(\.fileName))"
        )

        // Right-click new folder / new documents must land on disk and register as assets.
        var newJob = try makeEmptyTitleJob(order: "新建", folderName: "新建-测试", like: job, library: library)
        newJob.title = "新建测试"
        try save(newJob)
        try createFolder(jobID: newJob.id, slot: .incoming, parentPath: "", name: "归类A")
        let newJobAfterFolder = try requireJob(newJob.id)
        let newRoot = slotRootURL(job: newJobAfterFolder, slot: .incoming)!
        try require(
            fileManager.fileExists(atPath: newRoot.appendingPathComponent("归类A", isDirectory: true).path),
            "新建文件夹应真实落盘"
        )
        try createDocument(
            jobID: newJob.id, slot: .incoming, parentPath: "归类A", name: "空表.xlsx", kind: .excel
        )
        let newJobAfterDoc = try requireJob(newJob.id)
        try require(
            newJobAfterDoc.assets.contains { $0.fileName == "归类A/空表.xlsx" },
            "新建文档应登记为资产，实际 \(newJobAfterDoc.assets.map(\.fileName))"
        )
        try require(
            fileManager.fileExists(atPath: newRoot.appendingPathComponent("归类A/空表.xlsx").path),
            "新建文档应真实落盘"
        )
        try require(zipImported.title == "样张", "空标题应使用压缩包内的文件名，实际 \(zipImported.title)")

        // Disk resync: a file added in Finder must be picked up; a Finder folder rename must be adopted.
        let resyncJob = try makeEmptyTitleJob(order: "同步", folderName: "同步-测试", like: job, library: library)
        let resyncFolder = url(relativePath: resyncJob.relativePath, in: library)
        try Data("finder-added".utf8).write(
            to: resyncFolder.appendingPathComponent(Slot.incoming.folderName, isDirectory: true)
                .appendingPathComponent("手动放入.pdf")
        )
        let resyncCount = resyncFromDisk()
        try require(resyncCount > 0, "磁盘新增文件后 resync 应报告有变更")
        let resyncAfter = try requireJob(resyncJob.id)
        try require(
            resyncAfter.assets.contains { $0.fileName == "手动放入.pdf" && $0.slot == .incoming },
            "resync 应收录 Finder 手动放入的文件，实际 \(resyncAfter.assets.map(\.fileName))"
        )

        let renamedFolder = resyncFolder.deletingLastPathComponent().appendingPathComponent("改名后标题", isDirectory: true)
        try fileManager.moveItem(at: resyncFolder, to: renamedFolder)
        _ = resyncFromDisk()
        let renamedJob = try requireJob(resyncJob.id)
        try require(renamedJob.title == "改名后标题", "Finder 改名后标题应回填，实际 \(renamedJob.title)")
        try require(renamedJob.orderNumber == resyncJob.orderNumber, "Finder 改名不应改动单号，实际 \(renamedJob.orderNumber)")
        try require(
            renamedJob.assets.contains { $0.fileName == "手动放入.pdf" },
            "改名后 resync 不应丢失已收录的文件"
        )

        // An in-app rename followed by an immediate resync must keep the new title.
        var appRenamed = try requireJob(resyncJob.id)
        appRenamed.title = "软件内新名"
        try save(appRenamed)
        _ = resyncFromDisk()
        let afterAppRename = try requireJob(resyncJob.id)
        try require(afterAppRename.title == "软件内新名", "软件内改名后 resync 不应覆盖标题，实际 \(afterAppRename.title)")

        let mixRoot = tempRoot.appendingPathComponent("包裹", isDirectory: true)
        let mixDir = mixRoot.appendingPathComponent("子目录", isDirectory: true)
        try fileManager.createDirectory(at: mixDir, withIntermediateDirectories: true)
        try payload.write(to: mixDir.appendingPathComponent("two.txt"))
        try Data("different-bytes".utf8).write(to: mixDir.appendingPathComponent("one.txt"))
        try Data("fresh-bytes".utf8).write(to: mixDir.appendingPathComponent("fresh.txt"))
        let mixSession = ImportSession()
        let mixNeedsReview = mixSession.stage(
            urls: [mixRoot],
            preferredJobID: job.id,
            preferredSlot: .incoming,
            store: self
        )
        try require(mixNeedsReview, "文件夹里有相同内容或同名文件时应先确认")
        guard let duplicateItem = mixSession.items.first(where: { $0.relativePath == "包裹/子目录/two.txt" }) else {
            throw SelfCheckFailure(message: "确认单应按相对路径列出重复文件")
        }
        try require(duplicateItem.duplicateAssetID != nil, "相同字节应标为重复")
        guard let renamedItem = mixSession.items.first(where: { $0.relativePath == "包裹/子目录/one.txt" }) else {
            throw SelfCheckFailure(message: "确认单应按相对路径列出同名文件")
        }
        try require(renamedItem.sameNameDifferentContent, "同名但内容不同应提示")
        try require(renamedItem.duplicateAssetID == nil, "内容不同不应标成重复")
        mixSession.setSkipped(duplicateItem.id, true)
        try mixSession.apply(store: self, newJob: nil)
        let mixed = try requireJob(job.id)
        try require(
            !mixed.assets.contains { $0.fileName == "包裹/子目录/two.txt" },
            "跳过的文件不应放入"
        )
        try require(
            mixed.assets.contains { $0.fileName == "包裹/子目录/fresh.txt" },
            "同一文件夹里没被跳过的文件应放入"
        )
        try require(
            mixed.assets.contains { $0.fileName == "包裹/子目录/one.txt" },
            "同名不同内容的文件在确认后应放入"
        )

        var rejectedFolder = false
        do {
            _ = try importFile(source: nestedRoot, jobID: job.id, slot: .incoming, markDuplicateOf: nil)
        } catch {
            rejectedFolder = true
            try require(
                !error.localizedDescription.contains("请拖入文件，不要拖入文件夹"),
                "拒绝文件夹时不应再用旧文案"
            )
        }
        try require(rejectedFolder, "文件夹不能当成一个文件放入")

        try require(Self.storedOrderNumber("单号") == "", "占位「单号」应存成空单号")
        try require(Self.storedOrderNumber("  单号 ") == "", "带空格的占位单号应存成空单号")
        try require(Self.storedOrderNumber("PO-8") == "PO-8", "真实单号应原样保留")
        updateDefaultCustomer("  宏远印务  ")
        try require(defaultCustomer == "宏远印务", "默认客户应去掉首尾空格，实际 \(defaultCustomer)")
        updateDefaultCustomer("   ")
        try require(defaultCustomer == JobDefaults.customer, "空默认客户应回退到内置值，实际 \(defaultCustomer)")
        let placeholderJob = try createJob(customer: "测试客户", orderNumber: "单号", title: "占位单号", dueDate: nil)
        try require(placeholderJob.orderNumber.isEmpty, "占位「单号」不应写入工单")
        try require(
            placeholderJob.relativePath == "测试客户/-占位单号",
            "文件夹不应使用占位单号，实际 \(placeholderJob.relativePath)"
        )

        var fields = try requireJob(job.id)
        let assetCount = fields.assets.count
        fields.quantity = "5000"
        fields.material = "白卡"
        fields.isRush = true
        fields.note = "注意出血"
        try save(fields)
        reload()
        let loadedFields = try requireJob(job.id)
        try require(loadedFields.quantity == "5000", "数量没有读回来，实际 \(loadedFields.quantity)")
        try require(loadedFields.material == "白卡", "材质没有读回来，实际 \(loadedFields.material)")
        try require(loadedFields.isRush, "加急没有读回来")
        try require(loadedFields.note == "注意出血", "备注没有读回来")
        try require(loadedFields.assets.count == assetCount, "保存数量和材质不应改动文件")
        let fieldJSON = try String(contentsOf: folder.appendingPathComponent("job.json"), encoding: .utf8)
        try require(fieldJSON.contains("\"quantity\""), "job.json 应写下数量")
        try require(fieldJSON.contains("\"material\""), "job.json 应写下材质")
        try require(fieldJSON.contains("\"isRush\""), "job.json 应写下加急")

        let now = Date()
        var queueCalendar = Calendar.current
        queueCalendar.locale = Locale(identifier: "zh_CN")
        let yesterday = queueCalendar.date(byAdding: .day, value: -1, to: now) ?? now
        let tomorrow = queueCalendar.date(byAdding: .day, value: 1, to: now) ?? now
        let olderCreated = queueCalendar.date(byAdding: .day, value: -10, to: now) ?? now
        func sample(title: String, due: Date?, created: Date, rush: Bool) -> Job {
            Job(
                id: UUID(),
                customer: "麦克韦尔",
                orderNumber: "",
                title: title,
                dueDate: due,
                createdAt: created,
                note: "",
                isRush: rush,
                relativePath: "麦克韦尔/\(title)",
                waiveDieLine: false,
                waiveProcess: false,
                clientSentAt: nil,
                clientNote: "",
                colleagueSentAt: nil,
                colleagueNote: "",
                links: [],
                assets: []
            )
        }
        let rush = sample(title: "加急", due: tomorrow, created: olderCreated, rush: true)
        let overdue = sample(title: "过期", due: yesterday, created: olderCreated, rush: false)
        let dueToday = sample(title: "今天到期", due: now, created: olderCreated, rush: false)
        let newer = sample(title: "新建", due: nil, created: now, rush: false)
        let older = sample(title: "旧单", due: nil, created: olderCreated, rush: false)
        let sorted = [older, dueToday, rush, newer, overdue].sorted {
            Job.queueIsBefore($0, $1, now: now, calendar: queueCalendar)
        }
        try require(
            sorted.map(\.title) == ["加急", "过期", "今天到期", "新建", "旧单"],
            "排序应为加急、过期、今天到期、然后较新的在前，实际 \(sorted.map(\.title))"
        )
        try require(rush.belongsInToday(on: now, calendar: queueCalendar), "加急应出现在今天")
        try require(overdue.belongsInToday(on: now, calendar: queueCalendar), "过期应出现在今天")
        try require(dueToday.belongsInToday(on: now, calendar: queueCalendar), "今天到期应出现在今天")
        try require(newer.belongsInToday(on: now, calendar: queueCalendar), "今天新建应出现在今天")
        try require(!older.belongsInToday(on: now, calendar: queueCalendar), "更早且不急的工单不应出现在今天")
        var doneRush = rush
        doneRush.completedAt = now
        try require(doneRush.belongsInToday(on: now, calendar: queueCalendar), "今天完成的加急单仍应留在今天")
        var doneOlder = older
        doneOlder.completedAt = now
        try require(doneOlder.belongsInToday(on: now, calendar: queueCalendar), "今天完成的旧单也应出现在今天")
        var yesterdayRush = rush
        yesterdayRush.completedAt = yesterday
        try require(
            !yesterdayRush.belongsInToday(on: now, calendar: queueCalendar),
            "昨天完成的加急单不应再留在今天"
        )
        var yesterdayOverdue = overdue
        yesterdayOverdue.completedAt = yesterday
        try require(
            !yesterdayOverdue.belongsInToday(on: now, calendar: queueCalendar),
            "昨天完成的过期单不应再留在今天"
        )

        let autoDir = tempRoot.appendingPathComponent("auto-zip-src", isDirectory: true)
        try fileManager.createDirectory(at: autoDir, withIntermediateDirectories: true)
        try Data("zip-new".utf8).write(to: autoDir.appendingPathComponent("盒盖.pdf"))
        let autoZip = tempRoot.appendingPathComponent("新到文件.zip")
        try DropContents.makeZip(from: autoDir, to: autoZip)
        let auto = ImportSession()
        let autoReview = auto.stage(urls: [autoZip], preferredJobID: nil, preferredSlot: nil, store: self)
        try require(!autoReview, "没有工单且没有重复的压缩包应直接建单并放入")
        guard let created = jobs.first(where: { $0.title == "盒盖" }) else {
            throw SelfCheckFailure(message: "拖入的压缩包没有按里面的文件名建单，实际 \(jobs.map(\.title))")
        }
        try require(created.customer == JobDefaults.customer, "新工单客户应为麦克韦尔，实际 \(created.customer)")
        try require(created.orderNumber.isEmpty, "新工单不应写入占位单号")
        try require(!created.isRush && created.quantity.isEmpty && created.material.isEmpty, "新字段应有默认值")
        try require(
            created.assets.contains { $0.fileName == "盒盖.pdf" && $0.slot == .incoming },
            "压缩包里的文件应放进来稿，实际 \(created.assets.map(\.fileName))"
        )
        try require(fileManager.fileExists(atPath: autoZip.path), "建单时不应移走原来的压缩包")
        try require(selectedJobID == created.id, "放入后应选中新建的工单")
        try require(reveal?.jobID == created.id && reveal?.slot == .incoming, "放入后应打开来稿")

        let writer = LibraryFileWriter(
            url: movedURL,
            token: AssetDrag.fileToken(jobID: movedFolderJob.id, assetID: movedAsset.id)
        )
        let dragBoard = NSPasteboard(name: NSPasteboard.Name("prepress.selfcheck.drag"))
        dragBoard.clearContents()
        try require(dragBoard.writeObjects([writer]), "拖出文件应能写入粘贴板")
        let draggedURLs = dragBoard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        try require(
            draggedURLs?.contains { $0.standardizedFileURL.path == movedURL.standardizedFileURL.path } == true,
            "拖出应提供真实文件 URL，实际 \(draggedURLs?.map(\.path) ?? [])，类型 \(dragBoard.types ?? [])"
        )
        let draggedToken = dragBoard.pasteboardItems?.first?.string(forType: NSPasteboard.PasteboardType(FileDrag.internalType))
        try require(
            draggedToken == AssetDrag.fileToken(jobID: movedFolderJob.id, assetID: movedAsset.id),
            "拖出应带上工单内移动标记，实际 \(draggedToken ?? "无")"
        )
        dragBoard.clearContents()

        // In-app unzip of an already-stored archive.
        let unzipSrc = tempRoot.appendingPathComponent("unzip-src", isDirectory: true)
        try fileManager.createDirectory(at: unzipSrc, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: unzipSrc.appendingPathComponent("内层.pdf"))
        let storedZip = tempRoot.appendingPathComponent("已入库.zip")
        try DropContents.makeZip(from: unzipSrc, to: storedZip)
        let unzipJob = try makeEmptyTitleJob(order: "解压", folderName: "解压-测试", like: job, library: library)
        try mutate(unzipJob.id) { $0.title = "解压样张" }
        let zipAsset = try importFile(
            source: storedZip,
            jobID: unzipJob.id,
            slot: .incoming,
            markDuplicateOf: nil
        )
        let extracted = try unzipAsset(jobID: unzipJob.id, assetID: zipAsset.id)
        try require(extracted == 1, "解压应新增 1 个文件，实际 \(extracted)")
        let unzipped = try requireJob(unzipJob.id)
        try require(
            unzipped.assets.contains { $0.fileName == "内层.pdf" && $0.slot == .incoming },
            "解压出的文件应入库到同一栏目，实际 \(unzipped.assets.map(\.fileName))"
        )
        try require(
            !unzipped.assets.contains { $0.id == zipAsset.id },
            "解压成功后原压缩包不应继续留在栏目里"
        )

        // Non-zip archive (tar.gz) goes through the system bsdtar path.
        let tgzSrc = tempRoot.appendingPathComponent("tgz-src", isDirectory: true)
        try fileManager.createDirectory(at: tgzSrc, withIntermediateDirectories: true)
        try Data("tgz-inside".utf8).write(to: tgzSrc.appendingPathComponent("Tar内层.ai"))
        let tgzFile = tempRoot.appendingPathComponent("包.tar.gz")
        let tarProcess = Process()
        tarProcess.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        tarProcess.arguments = ["-czf", tgzFile.path, "-C", tgzSrc.path, "."]
        try tarProcess.run()
        tarProcess.waitUntilExit()
        try require(tarProcess.terminationStatus == 0, "应能用 bsdtar 创建 tar.gz 测试包")
        let tgzJob = try makeEmptyTitleJob(order: "解压2", folderName: "解压2-测试", like: job, library: library)
        try mutate(tgzJob.id) { $0.title = "tar包样张" }
        let tgzAsset = try importFile(source: tgzFile, jobID: tgzJob.id, slot: .incoming, markDuplicateOf: nil)
        let tgzCount = try unzipAsset(jobID: tgzJob.id, assetID: tgzAsset.id)
        try require(tgzCount >= 1, "tar.gz 应能解压出文件，实际 \(tgzCount)")
        let tgzUnzipped = try requireJob(tgzJob.id)
        try require(
            tgzUnzipped.assets.contains { $0.fileName.contains("Tar内层.ai") },
            "tar.gz 解压出的文件应入库，实际 \(tgzUnzipped.assets.map(\.fileName))"
        )

        // Print spec persistence.
        var probeSpec = PrintSpec(iccName: "FOGRA39", tacLimit: 280, bleedMM: 3, minFontPT: 6, note: "")
        updatePrintSpec(probeSpec, for: "打样客户")
        try require(printSpec(for: "打样客户").iccName == "FOGRA39", "印刷规范应保存到客户")
        try require(printSpec(for: "未知客户").iccName.isEmpty, "未配置客户应返回默认规范")
        resetPrintSpec(for: "打样客户")
        try require(printSpec(for: "打样客户").iccName.isEmpty, "重置后应清除客户规范")

        // PDF preflight: a PDF drawn with RGB fill must be flagged; invalid file degrades gracefully.
        let pdfURL = tempRoot.appendingPathComponent("预检.pdf")
        var media = CGRect(x: 0, y: 0, width: 595, height: 842)
        if let ctx = CGContext(pdfURL as CFURL, mediaBox: &media, nil) {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 72, y: 72, width: 200, height: 200))
            ctx.endPDFPage()
            ctx.closePDF()
        }
        let rgbIssues = PDFPreflight.check(file: pdfURL, spec: .default)
        try require(
            rgbIssues.contains { $0.title.contains("RGB") },
            "RGB 填色的 PDF 应被预检查出 RGB，实际 \(rgbIssues.map(\.title))"
        )
        let badIssues = PDFPreflight.check(file: sources.appendingPathComponent("missing.pdf"), spec: .default)
        try require(!badIssues.isEmpty, "无法解析的文件应返回降级提示而不是崩溃")

        // Preflight cache drives the 告警 sidebar filter and list badge.
        if let pdfAsset = created.assets.first(where: { PDFPreflight.isPDF(fileName: $0.fileName) }) {
            preflightCache[pdfAsset.sha256] = [
                PreflightIssue(severity: .warning, title: "检测到 RGB 颜色", detail: "测试")
            ]
            let flags = preflightFlags(for: created)
            try require(flags.contains(.rgb) && flags.contains(.warning), "缓存告警应产生 rgb/warning 标志，实际 \(flags)")
            try require(hasPreflightIssues(created), "有告警的工单应被筛选命中")
            try require(preflightIssueText(for: created).contains("RGB"), "告警文本应可用于搜索")

            // Renaming the PDF keeps its bytes (hence sha256) so preflight stays valid.
            try renameNode(
                jobID: created.id,
                slot: pdfAsset.slot,
                relativePath: pdfAsset.fileName,
                newName: "盒盖-改名.pdf"
            )
            let renamed = try requireJob(created.id)
            let renamedAsset = renamed.assets.first { $0.fileName == "盒盖-改名.pdf" }
            try require(renamedAsset?.sha256 == pdfAsset.sha256, "改名不应改变内容哈希")
            try require(hasPreflightIssues(renamed), "改名后预检告警仍应命中缓存")

            // Regression: renaming without an extension must keep ".pdf", otherwise
            // the file silently disappears from preflight.
            try renameNode(
                jobID: created.id,
                slot: pdfAsset.slot,
                relativePath: "盒盖-改名.pdf",
                newName: "盒盖最终版"
            )
            let extKept = try requireJob(created.id)
            let extAsset = extKept.assets.first { $0.fileName == "盒盖最终版.pdf" }
            try require(extAsset != nil, "改名不带扩展名时应自动补回 .pdf，实际 \(extKept.assets.map(\.fileName))")
            try require(PDFPreflight.isPDF(fileName: extAsset?.fileName ?? ""), "补回扩展名后仍应被识别为 PDF")
            try require(hasPreflightIssues(extKept), "保留扩展名后预检告警不应丢失")
        }

        // Multiple communication records persist, and legacy single fields migrate.
        do {
            var comm = try requireJob(job.id)
            comm.communications = [
                CommunicationEntry(direction: "client", note: "第一次回传，颜色偏红", createdAt: Date()),
                CommunicationEntry(direction: "colleague", note: "已调整 TAC 到 280", createdAt: Date().addingTimeInterval(60))
            ]
            try save(comm)
            let reloaded = try requireJob(job.id)
            try require(reloaded.communications.count == 2, "两条沟通记录应都持久化，实际 \(reloaded.communications.count)")
            try require(
                reloaded.communications.contains { $0.note.contains("TAC") },
                "沟通记录内容应读回"
            )
            let json = try String(contentsOf: url(relativePath: job.relativePath, in: library)
                .appendingPathComponent("job.json"), encoding: .utf8)
            try require(json.contains("communications"), "job.json 应写下多条沟通记录")

            // Legacy job.json without the communications key migrates old send-back
            // fields into the new list.
            var legacy = job
            legacy.communications = []
            legacy.clientNote = "旧客户备注"
            legacy.clientSentAt = Date()
            var legacyJSON = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(legacy)) as? [String: Any] ?? [:]
            legacyJSON.removeValue(forKey: "communications")
            let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
            let migrated = try JSONDecoder().decode(Job.self, from: legacyData)
            try require(migrated.communications.count == 1, "旧字段应迁移成一条记录，实际 \(migrated.communications.count)")
            try require(migrated.communications.first?.note == "旧客户备注", "迁移内容应正确")
        }

        // 工艺方案：用纸 + 后工序多选持久化，且缺口判定随之变化。
        do {
            var planJob = try requireJob(job.id)
            planJob.waiveProcess = false
            planJob.processPlan = ProcessPlan(
                boxType: "天地盒",
                paperItems: [
                    PaperItem(style: "天盒", paper: "300G单铜"),
                    PaperItem(style: "地盒", paper: "350G白卡")
                ],
                finishing: ["哑膜", "烫金", "击凸"],
                note: "烫金对位"
            )
            planJob.assets.removeAll { $0.slot == .process }
            try save(planJob)
            let reloaded = try requireJob(job.id)
            try require(reloaded.processPlan.boxType == "天地盒", "盒型应持久化")
            try require(reloaded.processPlan.paperItems.count == 2, "子规格应持久化，实际 \(reloaded.processPlan.paperItems.count)")
            try require(
                reloaded.processPlan.paperItems.first { $0.style == "天盒" }?.paper == "300G单铜",
                "每个子规格应单独记住用纸"
            )
            try require(reloaded.processPlan.finishing.count == 3, "后工序应持久化，实际 \(reloaded.processPlan.finishing.count)")
            try require(ProcessPlan.styles(for: "彩盒").contains("小盒"), "彩盒应有小盒子规格")
            try require(ProcessPlan.styles(for: "彩盒").contains("中盒"), "彩盒应有中盒子规格")
            try require(ProcessPlan.styles(for: "天地盒").contains("天盒"), "天地盒应有天盒子规格")

            // 旧数据迁移：paper 存盒型、后工序用带括号的旧名。
            var legacyPlan = ProcessPlan(paper: "飞机盒", finishing: ["覆膜（哑膜）", "UV（局部）"])
            legacyPlan.migrateLegacy()
            try require(legacyPlan.boxType == "飞机盒" && legacyPlan.paper.isEmpty, "旧盒型应从 paper 迁到 boxType")
            try require(legacyPlan.finishing == ["哑膜", "局部UV"], "旧后工序名应迁移，实际 \(legacyPlan.finishing)")

            // 真实库里的旧 job.json：processPlan 缺 boxType 甚至整个 plan，必须能容错解码，
            // 否则 scan 会报 "The data couldn't be read because it is missing"。
            let partialPlanJSON = #"{"paper":"300G单铜","finishing":["覆膜（哑膜）"],"note":"旧备注"}"#
            let partialPlan = try Self.makeDecoder().decode(ProcessPlan.self, from: Data(partialPlanJSON.utf8))
            try require(partialPlan.boxType.isEmpty, "缺 boxType 的旧工艺方案应容错解码")
            try require(partialPlan.finishing == ["哑膜"], "缺 boxType 时后工序仍应迁移并保留")

            var jobWithoutPlan = job
            jobWithoutPlan.processPlan = ProcessPlan()
            var jobJSONObj = try JSONSerialization.jsonObject(with: try Self.makeEncoder().encode(jobWithoutPlan)) as? [String: Any] ?? [:]
            var planObj = jobJSONObj["processPlan"] as? [String: Any] ?? [:]
            planObj.removeValue(forKey: "boxType")
            jobJSONObj["processPlan"] = planObj
            let jobWithOldPlan = try Self.makeDecoder().decode(Job.self, from: try JSONSerialization.data(withJSONObject: jobJSONObj))
            try require(jobWithOldPlan.title == job.title, "缺 boxType 的旧工单应能完整解码，不应报读取失败")

            try require(!reloaded.gaps.contains(.process), "填了工艺方案后不应再报缺工艺")
            try require(reloaded.slotFill(.process) == .present, "工艺方案已填应显示就绪")
            try require(reloaded.branchStatus(for: .process).contains("方案已填"), "工艺分支状态应反映已选项")
        }

        // 排序：修改日期、手动顺序、工单移动。
        do {
            let savedMode = sortMode
            defer { setSortMode(savedMode) }

            var touch = try requireJob(job.id)
            touch.note = "触发修改日期"
            try save(touch)
            let touched = try requireJob(job.id)
            try require(touched.modifiedAt >= touch.createdAt, "修改日期不应早于创建日期")

            setSortMode(.modifiedDesc)
            if let first = jobs.first {
                let latest = jobs.max { $0.modifiedAt < $1.modifiedAt }
                try require(first.id == latest?.id, "修改日期排序应把最近修改的工单排最前")
            }

            setSortMode(.manual)
            let ids = jobs.map(\.id)
            if ids.count >= 2 {
                let firstID = ids[0]
                let secondID = ids[1]
                try moveJob(jobID: firstID, beforeJobID: ids.last)
                let movedJobs = try requireJob(firstID)
                try require(jobs.last?.id == firstID || movedJobs.manualOrder >= 0, "手动移动应更新顺序")
                // Move a job before a specific neighbour.
                try moveJob(jobID: firstID, beforeJobID: secondID)
                let order = jobs.map(\.id)
                if let fi = order.firstIndex(of: firstID), let si = order.firstIndex(of: secondID) {
                    try require(fi < si, "手动移动应把工单放到目标之前，实际 \(fi) vs \(si)")
                }
            }
        }

        // AI 版本识别（制作软件元数据）。
        do {
            try require(PDFPreflight.illustratorVersion(from: "Adobe Illustrator 27.0.0") == "27.0.0", "应识别 AI 27")
            try require(PDFPreflight.illustratorVersion(from: "Illustrator(R) 24.1") == "24.1", "应识别 AI 24.1")
            try require(PDFPreflight.illustratorVersion(from: "Adobe Photoshop 2024") == nil, "非 AI 软件不应误报")
        }

        // 自定义用纸 / 后工序选项增删持久化。
        do {
            addCustomPaper("特规象牙卡")
            addCustomPaper("  特规象牙卡  ")
            try require(customPapers == ["特规象牙卡"], "自定义用纸应去重持久化，实际 \(customPapers)")
            addCustomFinishing("激光模切")
            try require(customFinishing.contains("激光模切"), "自定义后工序应持久化")
            try require(ProcessPlan.boxTypes.contains("彩盒"), "应内置彩盒盒型")
            try require(ProcessPlan.boxTypes.contains("天地盒"), "应内置天地盒")
            try require(ProcessPlan.boxTypes.contains("飞机盒"), "应内置飞机盒")
            try require(!ProcessPlan.paperOptions.contains("彩盒"), "盒型不应混在用纸选项里")
            try require(ProcessPlan.finishingGroups.first?.options.contains("哑膜") == true, "覆膜组应含哑膜")
            try require(ProcessPlan.finishingGroups.first?.options.contains("触感膜") == true, "覆膜组应含触感膜")
            removeCustomPaper("特规象牙卡")
            removeCustomFinishing("激光模切")
            try require(!customPapers.contains("特规象牙卡") && !customFinishing.contains("激光模切"), "删除自定义选项应生效")

            // 分组自定义后工序、隐藏与恢复（用临时名，避免改动用户真实设置）。
            addCustomFinishing("自检彩虹膜", to: "覆膜")
            try require(finishingOptions(in: "覆膜").contains("自检彩虹膜"), "组内自定义后工序应出现在对应分组")
            hideFinishingOption("自检临时项")
            try require(hiddenFinishingOptions.contains("自检临时项"), "隐藏选项应被记录以便恢复")
            unhideFinishingOption("自检临时项")
            try require(!hiddenFinishingOptions.contains("自检临时项"), "恢复后隐藏记录应清除")
            removeCustomFinishing("自检彩虹膜", from: "覆膜")
            try require(!finishingOptions(in: "覆膜").contains("自检彩虹膜"), "删除组内自定义后工序应生效")

            addCustomStyle("特大盒", for: "彩盒")
            addCustomStyle("小盒", for: "彩盒") // 内置项应被忽略
            try require(styles(for: "彩盒").contains("特大盒"), "自定义子规格应加入对应盒型")
            try require(styles(for: "彩盒").filter { $0 == "小盒" }.count == 1, "内置与自定义子规格不应重复")
            removeCustomStyle("特大盒", for: "彩盒")
            try require(!styles(for: "彩盒").contains("特大盒"), "删除自定义子规格应生效")
        }

        // Release regressions from the job-list and file-slot audit.
        do {
            try require(findByHash("") == nil, "空哈希不应命中任何文件")
            try require(findByHash("   ") == nil, "空白哈希不应命中任何文件")

            try require(
                FileSearchMatch.noMatches(fileNames: ["盒盖.pdf", "说明.txt"], query: "盒盖", typeFilter: "") == false,
                "文件名能匹配时不应显示没有匹配"
            )
            try require(
                FileSearchMatch.noMatches(fileNames: ["盒盖.pdf", "说明.txt"], query: "没有这个", typeFilter: "") == true,
                "真正搜不到时应显示没有匹配"
            )

            var gapJob = try requireJob(job.id)
            gapJob.assets.removeAll { $0.slot == .output }
            gapJob.completedAt = nil
            try save(gapJob)
            var refused = false
            do {
                try setCompleted(jobID: job.id, completed: true)
            } catch {
                refused = true
                try require(
                    error.localizedDescription.contains("缺输出") || error.localizedDescription.contains("还不能完成"),
                    "有缺口时完成应说明缺项，实际 \(error.localizedDescription)"
                )
            }
            try require(refused, "仍有缺口时不应完成")
            try require(try requireJob(job.id).completedAt == nil, "被拒绝的完成不应写下完成时间")

            let processFile = sources.appendingPathComponent("工艺说明.txt")
            try Data("process-file".utf8).write(to: processFile)
            _ = try importFile(source: processFile, jobID: job.id, slot: .process, markDuplicateOf: nil)
            let withProcess = try requireJob(job.id)
            try require(
                withProcess.assets.contains { $0.slot == .process && $0.fileName == "工艺说明.txt" },
                "工艺栏目应能保存文件，实际 \(withProcess.assets.map(\.fileName))"
            )
            try require(
                withProcess.branchStatus(for: .process).contains("文件"),
                "工艺状态应提到文件，实际 \(withProcess.branchStatus(for: .process))"
            )

            let planCount = ProcessPlan(
                boxType: "彩盒",
                paperItems: [PaperItem(style: "小盒", paper: "350G单铜")],
                finishing: ["哑膜"]
            )
            try require(planCount.filledCount >= 3, "工艺项数应计入盒型、子规格用纸和后工序，实际 \(planCount.filledCount)")
            try require(planCount.searchText.contains("彩盒") && planCount.searchText.contains("350G单铜"), "工艺方案文本应可搜索")

            let shared = sources.appendingPathComponent("共用内容.txt")
            try Data("shared-bytes-for-unzip".utf8).write(to: shared)
            let owner = try createJob(customer: "测试客户", orderNumber: "HASH-A", title: "先有文件", dueDate: nil)
            _ = try importFile(source: shared, jobID: owner.id, slot: .incoming, markDuplicateOf: nil)
            let unzipOther = tempRoot.appendingPathComponent("other-zip-src", isDirectory: true)
            try fileManager.createDirectory(at: unzipOther, withIntermediateDirectories: true)
            try Data("shared-bytes-for-unzip".utf8).write(to: unzipOther.appendingPathComponent("共用内容.txt"))
            let otherZip = tempRoot.appendingPathComponent("另一单.zip")
            try DropContents.makeZip(from: unzipOther, to: otherZip)
            let otherJob = try createJob(customer: "测试客户", orderNumber: "HASH-B", title: "后解压", dueDate: nil)
            let otherAsset = try importFile(source: otherZip, jobID: otherJob.id, slot: .incoming, markDuplicateOf: nil)
            let otherCount = try unzipAsset(jobID: otherJob.id, assetID: otherAsset.id)
            try require(otherCount >= 1, "另一单已有相同内容时，本单解压仍应放入，实际 \(otherCount)")
            let otherAfter = try requireJob(otherJob.id)
            try require(
                otherAfter.assets.contains { $0.fileName == "共用内容.txt" },
                "解压不应因为别的工单已有相同哈希而跳过，实际 \(otherAfter.assets.map(\.fileName))"
            )

            let gone = try createJob(customer: "测试客户", orderNumber: "GONE", title: "将被删除", dueDate: nil)
            let goneFolder = url(relativePath: gone.relativePath, in: library)
            try fileManager.removeItem(at: goneFolder)
            _ = resyncFromDisk()
            try require(!jobs.contains { $0.id == gone.id }, "访达里删掉的工单文件夹不应再出现在列表里")

            try require(
                !MaterialField.presets.contains("小盒")
                    && !MaterialField.presets.contains("天地盒")
                    && !MaterialField.presets.contains("书型盒")
                    && !MaterialField.presets.contains("磁吸盒"),
                "材质预设不应混入盒型"
            )
        }
    }

    private func makeEmptyTitleJob(order: String, folderName: String, like source: Job, library: URL) throws -> Job {
        var blank = source
        blank.id = UUID()
        blank.title = ""
        blank.orderNumber = order
        blank.assets = []
        blank.links = []
        blank.completedAt = nil
        blank.clientSentAt = nil
        blank.colleagueSentAt = nil
        blank.clientNote = ""
        blank.colleagueNote = ""
        blank.note = ""
        blank.dueDate = nil
        blank.waiveDieLine = false
        blank.waiveProcess = false
        blank.quantity = ""
        blank.material = ""
        blank.isRush = false
        blank.relativePath = "测试客户/\(folderName)"
        blank.createdAt = Date()
        try ensureSlotFolders(for: blank, libraryURL: library)
        try writeJobFile(blank, libraryURL: library)
        reload()
        return try requireJob(blank.id)
    }

    // MARK: - Notifications

    func notificationBody(for jobs: [Job]) -> String {
        let labels = jobs.prefix(3).map(\.shortLabel).filter { !$0.isEmpty }
        if labels.isEmpty {
            return "还有 \(jobs.count) 单未完成"
        }
        return "还有 \(jobs.count) 单未完成：\(labels.joined(separator: "、"))"
    }

    private func scheduleReminder() {
        guard updatesNotifications else { return }
        Notifier.rescheduleDaily(
            hour: reminderHour,
            minute: reminderMinute,
            enabled: dailyReminderEnabled,
            body: notificationBody(for: incompleteJobs)
        )
    }

    private func postLaunchSummaryIfNeeded() {
        guard !Self.didPostLaunchSummary else { return }
        Self.didPostLaunchSummary = true
        let pending = incompleteJobs
        guard !pending.isEmpty else { return }
        Notifier.notifyLaunchSummary(
            incomplete: pending.count,
            highlights: notificationBody(for: pending)
        )
    }

    // MARK: - Persistence helpers

    private func mutate(_ jobID: UUID, _ change: (inout Job) throws -> Void) throws {
        guard var job = jobs.first(where: { $0.id == jobID }) else { throw LibraryError.jobNotFound }
        try change(&job)
        try save(job)
    }

    private func scan(_ root: URL) throws -> (jobs: [Job], problems: [String]) {
        var loaded: [Job] = []
        var problems: [String] = []
        let customers = try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        for customerURL in customers {
            let customerName = customerURL.lastPathComponent
            if customerName.hasPrefix(".") || !isDirectory(customerURL) { continue }
            let jobDirs = try fileManager.contentsOfDirectory(
                at: customerURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for jobDir in jobDirs {
                let folderName = jobDir.lastPathComponent
                if folderName.hasPrefix(".") || !isDirectory(jobDir) { continue }
                let jsonURL = jobDir.appendingPathComponent("job.json")
                guard fileManager.fileExists(atPath: jsonURL.path) else { continue }
                do {
                    let data = try Data(contentsOf: jsonURL)
                    var job = try Self.makeDecoder().decode(Job.self, from: data)
                    job.relativePath = "\(customerName)/\(folderName)"
                    loaded.append(job)
                } catch {
                    var detail = error.localizedDescription
                    if let decoding = error as? DecodingError {
                        switch decoding {
                        case .keyNotFound(let key, let context):
                            detail = "缺少字段 \(key.stringValue)（路径 \(context.codingPath.map(\.stringValue).joined(separator: "."))）"
                        case .typeMismatch(let type, let context):
                            detail = "字段类型不符 \(type)（路径 \(context.codingPath.map(\.stringValue).joined(separator: "."))）"
                        case .valueNotFound(let type, let context):
                            detail = "字段值为空 \(type)（路径 \(context.codingPath.map(\.stringValue).joined(separator: "."))）"
                        case .dataCorrupted(let context):
                            detail = "数据损坏（路径 \(context.codingPath.map(\.stringValue).joined(separator: "."))）"
                        @unknown default:
                            break
                        }
                    }
                    problems.append("无法读取 \(customerName)/\(folderName)：\(detail)")
                }
            }
        }
        return (loaded, problems)
    }

    private func moveJobFolder(from sourcePath: String, to destinationPath: String, libraryURL: URL) throws {
        let source = url(relativePath: sourcePath, in: libraryURL)
        let destination = url(relativePath: destinationPath, in: libraryURL)
        guard fileManager.fileExists(atPath: source.path) else { throw LibraryError.missingFolder }
        if fileManager.fileExists(atPath: destination.path) {
            throw LibraryError.duplicateFolder
        }
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.moveItem(at: source, to: destination)
        removeCustomerFolderIfEmpty(source.deletingLastPathComponent())
    }

    private func removeCustomerFolderIfEmpty(_ folder: URL) {
        guard let items = try? fileManager.contentsOfDirectory(atPath: folder.path), items.isEmpty else { return }
        try? fileManager.removeItem(at: folder)
    }

    private func ensureSlotFolders(for job: Job, libraryURL: URL) throws {
        let folder = url(relativePath: job.relativePath, in: libraryURL)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        for slot in Slot.allCases {
            try fileManager.createDirectory(
                at: folder.appendingPathComponent(slot.folderName, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }

    private func writeJobFile(_ job: Job, libraryURL: URL) throws {
        let folder = url(relativePath: job.relativePath, in: libraryURL)
        let data = try Self.makeEncoder().encode(job)
        try data.write(to: folder.appendingPathComponent("job.json"), options: .atomic)
    }

    private func jobFolderURL(_ job: Job) -> URL? {
        guard let libraryURL else { return nil }
        return url(relativePath: job.relativePath, in: libraryURL)
    }

    private func url(relativePath: String, in root: URL) -> URL {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).reduce(root) { partial, component in
            partial.appendingPathComponent(String(component))
        }
    }

    private func makeRelativePath(customer: String, orderNumber: String, title: String) -> String {
        let customerPart = sanitize(customer, allowEmpty: false)
        let orderPart = sanitize(orderNumber, allowEmpty: true)
        let titlePart = sanitize(title, allowEmpty: false)
        return "\(customerPart)/\(orderPart)-\(titlePart)"
    }

    private func sanitize(_ raw: String, allowEmpty: Bool) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if scalar == "/" || scalar == ":" || scalar == "\\" || scalar.value < 0x20 {
                scalars.append("－")
            } else {
                scalars.append(scalar)
            }
        }
        value = String(scalars)
        while value.hasPrefix(".") {
            value.removeFirst()
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            return allowEmpty ? "" : "未命名"
        }
        return value
    }

    private func uniqueRelativeFilePath(preferred: String, in slotRoot: URL) -> String {
        let parts = preferred.split(separator: "/").map(String.init)
        guard let fileName = parts.last else { return preferred }
        let parents = parts.dropLast()
        let parentURL = parents.reduce(slotRoot) { partial, part in
            partial.appendingPathComponent(part, isDirectory: true)
        }
        let unique = uniqueFileName(preferred: fileName, in: parentURL)
        return (parents + [unique]).joined(separator: "/")
    }

    private func uniqueFolderPath(preferred: String, in slotRoot: URL) -> String {
        let parts = preferred.split(separator: "/").map(String.init)
        guard let name = parts.last else { return preferred }
        let parents = parts.dropLast()
        func candidate(_ index: Int) -> String {
            let folderName = index <= 1 ? name : "\(name) \(index)"
            return (parents + [folderName]).joined(separator: "/")
        }
        var index = 1
        while let url = SlotPath.appending(candidate(index), to: slotRoot),
              fileManager.fileExists(atPath: url.path) {
            index += 1
            if index > 10_000 { break }
        }
        return candidate(index)
    }

    private func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func uniqueFileName(preferred: String, in directory: URL) -> String {
        let cleaned = (preferred as NSString).lastPathComponent
        let baseName = cleaned.isEmpty ? "未命名" : cleaned
        let ext = (baseName as NSString).pathExtension
        let base = (baseName as NSString).deletingPathExtension
        func candidate(_ index: Int) -> String {
            if index <= 1 { return baseName }
            if ext.isEmpty { return "\(base) \(index)" }
            return "\(base) \(index).\(ext)"
        }
        var index = 1
        while fileManager.fileExists(atPath: directory.appendingPathComponent(candidate(index)).path) {
            index += 1
            if index > 10_000 { break }
        }
        return candidate(index)
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func byteCount(of url: URL) throws -> Int64 {
        if isDirectory(url) {
            guard let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            var total: Int64 = 0
            for case let file as URL in enumerator {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
            return total
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func locatedAsset(jobID: UUID, assetID: UUID) -> URL? {
        guard let job = jobs.first(where: { $0.id == jobID }),
              let asset = job.assets.first(where: { $0.id == assetID }) else { return nil }
        return assetURL(asset: asset, job: job)
    }

    private func containsKeyword(_ name: String, _ keywords: [String]) -> Bool {
        for keyword in keywords {
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if name.range(of: trimmed, options: .caseInsensitive) != nil { return true }
        }
        return false
    }

    private func mostRecent(_ list: [Job]) -> Job? {
        list.max { lhs, rhs in
            if lhs.createdAt == rhs.createdAt {
                return lhs.id.uuidString > rhs.id.uuidString
            }
            return lhs.createdAt < rhs.createdAt
        }
    }

    private func requireJob(_ id: UUID) throws -> Job {
        guard let job = jobs.first(where: { $0.id == id }) else {
            throw SelfCheckFailure(message: "工单从列表里消失了")
        }
        return job
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfCheckFailure(message: message) }
    }

    private func withAccess<T>(to url: URL, _ body: () throws -> T) throws -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        return try body()
    }

    private func beginSecurityScope(_ url: URL) {
        if scopeStarted, let scopedURL {
            scopedURL.stopAccessingSecurityScopedResource()
        }
        scopeStarted = false
        scopedURL = url
        scopeStarted = url.startAccessingSecurityScopedResource()
    }

    private func loadPersistedSettings() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.rules),
           let rules = try? JSONDecoder().decode(SlotRules.self, from: data) {
            slotRules = rules
        }
        if let customer = defaults.string(forKey: Keys.defaultCustomer) {
            let name = customer.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultCustomer = name.isEmpty ? JobDefaults.customer : name
        }
        if let data = defaults.data(forKey: Keys.printSpecs),
           let specs = try? JSONDecoder().decode([String: PrintSpec].self, from: data) {
            printSpecs = specs
        }
        if defaults.object(forKey: Keys.reminderHour) != nil {
            reminderHour = min(23, max(0, defaults.integer(forKey: Keys.reminderHour)))
        }
        if defaults.object(forKey: Keys.reminderMinute) != nil {
            reminderMinute = min(59, max(0, defaults.integer(forKey: Keys.reminderMinute)))
        }
        if defaults.object(forKey: Keys.reminderEnabled) != nil {
            dailyReminderEnabled = defaults.bool(forKey: Keys.reminderEnabled)
        }
        if let raw = defaults.string(forKey: Keys.sortMode),
           let mode = JobSortMode(rawValue: raw) {
            sortMode = mode
        }
        customBoxes = Self.stringArray(defaults.stringArray(forKey: Keys.customBoxes))
        customPapers = Self.stringArray(defaults.stringArray(forKey: Keys.customPapers))
        customFinishing = Self.stringArray(defaults.stringArray(forKey: Keys.customFinishing))
        customFinishingGroups = Self.stringArray(defaults.stringArray(forKey: Keys.customFinishingGroups))
        if let data = defaults.data(forKey: Keys.customFinishingByGroup),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            customFinishingByGroup = decoded
        }
        hiddenFinishingOptions = Self.stringArray(defaults.stringArray(forKey: Keys.hiddenFinishingOptions))
        if let data = defaults.data(forKey: Keys.customStylesByBox),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            customStylesByBox = decoded
        }
        if let data = defaults.data(forKey: Keys.preflightChecks),
           let decoded = try? JSONDecoder().decode(PreflightChecks.self, from: data) {
            preflightChecks = decoded
        }
    }

    func setPreflightChecks(_ checks: PreflightChecks) {
        preflightChecks = checks
        preflightCache.removeAll()
        guard let data = try? JSONEncoder().encode(checks) else { return }
        UserDefaults.standard.set(data, forKey: Keys.preflightChecks)
    }

    private static func stringArray(_ raw: [String]?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        return raw.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    func addCustomBox(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !ProcessPlan.boxTypes.contains(value),
              !customBoxes.contains(value) else { return }
        customBoxes.append(value)
        UserDefaults.standard.set(customBoxes, forKey: Keys.customBoxes)
    }

    func removeCustomBox(_ value: String) {
        customBoxes.removeAll { $0 == value }
        UserDefaults.standard.set(customBoxes, forKey: Keys.customBoxes)
    }

    func addCustomPaper(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !ProcessPlan.paperOptions.contains(value),
              !customPapers.contains(value) else { return }
        customPapers.append(value)
        UserDefaults.standard.set(customPapers, forKey: Keys.customPapers)
    }

    func removeCustomPaper(_ value: String) {
        customPapers.removeAll { $0 == value }
        UserDefaults.standard.set(customPapers, forKey: Keys.customPapers)
    }

    func addCustomFinishing(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !ProcessPlan.finishingOptions.contains(value),
              !customFinishing.contains(value) else { return }
        customFinishing.append(value)
        UserDefaults.standard.set(customFinishing, forKey: Keys.customFinishing)
    }

    func removeCustomFinishing(_ value: String) {
        customFinishing.removeAll { $0 == value }
        UserDefaults.standard.set(customFinishing, forKey: Keys.customFinishing)
    }

    /// 分组实际展示项：内置（排除已隐藏）+ 该组自定义项，顺序稳定、去重。
    func finishingOptions(in group: String) -> [String] {
        let hidden = Set(hiddenFinishingOptions)
        let builtin: [String]
        if group == "自定义" {
            builtin = customFinishing
        } else {
            builtin = ProcessPlan.finishingGroups.first { $0.name == group }?.options ?? []
        }
        let custom = group == "自定义" ? [] : (customFinishingByGroup[group] ?? [])
        var seen = Set<String>()
        return (builtin + custom).filter { !hidden.contains($0) && seen.insert($0).inserted }
    }

    /// 往指定分组追加自定义后工序，例如「覆膜」组里加「彩虹膜」。
    func addCustomFinishing(_ raw: String, to group: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if group == "自定义" {
            addCustomFinishing(value)
            return
        }
        guard ProcessPlan.finishingGroups.contains(where: { $0.name == group })
                || customFinishingGroups.contains(group) else { return }
        guard !ProcessPlan.finishingOptions.contains(value), !customFinishing.contains(value) else { return }
        var list = customFinishingByGroup[group] ?? []
        if !list.contains(value) { list.append(value) }
        customFinishingByGroup[group] = list
        hiddenFinishingOptions.removeAll { $0 == value }
        persistGroupFinishing()
        persistHiddenFinishing()
    }

    func addCustomFinishingGroup(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "自定义",
              !ProcessPlan.finishingGroups.contains(where: { $0.name == value }),
              !customFinishingGroups.contains(value) else { return }
        customFinishingGroups.append(value)
        UserDefaults.standard.set(customFinishingGroups, forKey: Keys.customFinishingGroups)
    }

    func removeCustomFinishingGroup(_ value: String) {
        customFinishingGroups.removeAll { $0 == value }
        UserDefaults.standard.set(customFinishingGroups, forKey: Keys.customFinishingGroups)
        // Keep the options by folding them into the flat 自定义 group.
        if let options = customFinishingByGroup.removeValue(forKey: value) {
            for option in options where !customFinishing.contains(option) {
                customFinishing.append(option)
            }
            UserDefaults.standard.set(customFinishing, forKey: Keys.customFinishing)
            persistGroupFinishing()
        }
    }

    func removeCustomFinishing(_ value: String, from group: String) {
        guard var list = customFinishingByGroup[group] else { return }
        list.removeAll { $0 == value }
        if list.isEmpty { customFinishingByGroup.removeValue(forKey: group) }
        else { customFinishingByGroup[group] = list }
        persistGroupFinishing()
    }

    /// 隐藏不需要的选项（如「撒粉」）。自定义项会一并从自定义管理区移除。
    func hideFinishingOption(_ value: String) {
        guard !value.isEmpty else { return }
        if !hiddenFinishingOptions.contains(value) { hiddenFinishingOptions.append(value) }
        removeCustomFinishing(value)
        for group in Array(customFinishingByGroup.keys) {
            removeCustomFinishing(value, from: group)
        }
        persistHiddenFinishing()
    }

    func unhideFinishingOption(_ value: String) {
        hiddenFinishingOptions.removeAll { $0 == value }
        persistHiddenFinishing()
    }

    private func persistGroupFinishing() {
        guard let data = try? JSONEncoder().encode(customFinishingByGroup) else { return }
        UserDefaults.standard.set(data, forKey: Keys.customFinishingByGroup)
    }

    private func persistHiddenFinishing() {
        UserDefaults.standard.set(hiddenFinishingOptions, forKey: Keys.hiddenFinishingOptions)
    }

    func styles(for boxType: String) -> [String] {
        let builtin = ProcessPlan.styles(for: boxType)
        let custom = customStylesByBox[boxType] ?? []
        var seen = Set<String>()
        return (builtin + custom).filter { seen.insert($0).inserted }
    }

    func addCustomStyle(_ raw: String, for boxType: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !boxType.isEmpty,
              !ProcessPlan.styles(for: boxType).contains(value) else { return }
        var list = customStylesByBox[boxType] ?? []
        if !list.contains(value) { list.append(value) }
        customStylesByBox[boxType] = list
        persistCustomStyles()
    }

    func removeCustomStyle(_ value: String, for boxType: String) {
        var list = customStylesByBox[boxType] ?? []
        list.removeAll { $0 == value }
        if list.isEmpty { customStylesByBox.removeValue(forKey: boxType) }
        else { customStylesByBox[boxType] = list }
        persistCustomStyles()
    }

    private func persistCustomStyles() {
        guard let data = try? JSONEncoder().encode(customStylesByBox) else { return }
        UserDefaults.standard.set(data, forKey: Keys.customStylesByBox)
    }

    private func saveBookmark(for url: URL) {
        let defaults = UserDefaults.standard
        defaults.set(url.path, forKey: Keys.path)
        let data = (try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        if let data {
            defaults.set(data, forKey: Keys.bookmark)
        }
    }

    private func resolveStoredLibraryURL() -> URL? {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.bookmark), let url = resolveBookmark(data) {
            if fileManager.fileExists(atPath: url.path) { return url }
        }
        if let path = defaults.string(forKey: Keys.path) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if fileManager.fileExists(atPath: path) { return url }
            return url
        }
        return nil
    }

    private func resolveBookmark(_ data: Data) -> URL? {
        var stale = false
        let optionSets: [URL.BookmarkResolutionOptions] = [.withSecurityScope, []]
        for options in optionSets {
            if let url = try? URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale) {
                if stale, persistsLibraryChoice {
                    saveBookmark(for: url)
                }
                return url
            }
        }
        return nil
    }

    private func snapshotDefaults() -> [String: Any] {
        var snapshot: [String: Any] = [:]
        for key in Keys.all {
            if let value = UserDefaults.standard.object(forKey: key) {
                snapshot[key] = value
            }
        }
        return snapshot
    }

    private func restoreDefaults(_ snapshot: [String: Any]) {
        let defaults = UserDefaults.standard
        for key in Keys.all {
            if let value = snapshot[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
