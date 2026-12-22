import Foundation
import Darwin

enum FileKind {
    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A real folder. Bundles such as .ai or .app keep their extension and stay one file.
    static func isExplodableFolder(_ url: URL) -> Bool {
        isDirectory(url) && url.pathExtension.isEmpty
    }

    static func isZip(_ url: URL) -> Bool {
        !isDirectory(url) && url.pathExtension.lowercased() == "zip"
    }

    /// Archive formats libarchive (bsdtar) can read. zip keeps using ditto; the rest
    /// are expanded with the system bsdtar, so no third-party tools are required.
    static let archiveExtensions: Set<String> = [
        "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz"
    ]

    static func archiveExtension(_ url: URL) -> String? {
        guard !isDirectory(url) else { return nil }
        let ext = url.pathExtension.lowercased()
        return archiveExtensions.contains(ext) ? ext : nil
    }

    static func isArchive(_ url: URL) -> Bool {
        archiveExtension(url) != nil
    }

    static func isArchiveName(_ name: String) -> Bool {
        archiveExtensions.contains((name as NSString).pathExtension.lowercased())
    }
}

/// One dropped file, folder, or zip, expanded into files that keep their relative paths.
struct DropContents {
    struct File {
        var sourceURL: URL
        var relativePath: String
        var notice: String?
        /// The archive itself is kept alongside its extracted contents.
        var isOriginalArchive: Bool = false
    }

    var files: [File]
    var warnings: [String]
    var scratchDirectories: [URL]
    /// extraction stopped because the archive is password protected
    var passwordRequired: Bool = false

    func cleanup() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func collect(url: URL, password: String? = nil) -> DropContents {
        let name = url.lastPathComponent
        if name.hasPrefix(".") {
            return DropContents(files: [], warnings: [], scratchDirectories: [])
        }
        if let ext = FileKind.archiveExtension(url) {
            return collectArchive(url, ext: ext, password: password)
        }
        if FileKind.isExplodableFolder(url) {
            return collectFolder(url)
        }
        guard let relative = SlotPath.normalize(name), !SlotPath.isHidden(relative) else {
            return DropContents(files: [], warnings: ["已跳过不安全的文件名：\(name)"], scratchDirectories: [])
        }
        return DropContents(
            files: [File(sourceURL: url, relativePath: relative, notice: nil)],
            warnings: [],
            scratchDirectories: []
        )
    }

    /// Used by the self-check to build a zip the same way a customer archive arrives.
    static func makeZip(from directory: URL, to zipFile: URL) throws {
        if FileManager.default.fileExists(atPath: zipFile.path) {
            try FileManager.default.removeItem(at: zipFile)
        }
        try runDitto(arguments: ["-c", "-k", directory.path, zipFile.path])
    }

    private static func collectFolder(_ folder: URL) -> DropContents {
        let name = folder.lastPathComponent
        guard SlotPath.normalize(name) != nil else {
            return DropContents(files: [], warnings: ["已跳过不安全的文件夹：\(name)"], scratchDirectories: [])
        }
        var collected = collectTree(root: folder, pathPrefix: name)
        if collected.files.isEmpty {
            collected.warnings.append("「\(name)」里没有可放入的文件")
        }
        return collected
    }

    private static func collectArchive(_ archiveURL: URL, ext: String, password: String?) -> DropContents {
        let name = archiveURL.lastPathComponent
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrepressDeskArchive-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            // ditto has no non-interactive password flag, so every password attempt
            // goes through bsdtar (libarchive handles encrypted zip/7z/rar).
            if let password, !password.isEmpty {
                try runProcess("/usr/bin/bsdtar", [
                    "-xf", archiveURL.path, "-C", scratch.path, "--passphrase", password
                ])
            } else if ext == "zip" {
                try runProcess("/usr/bin/ditto", ["-x", "-k", archiveURL.path, scratch.path])
            } else {
                try runProcess("/usr/bin/bsdtar", ["-xf", archiveURL.path, "-C", scratch.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if looksLikePasswordError(detail) {
                // Signal the caller to prompt; the archive itself is still stored.
                var passwordOnly = archiveFiles(archiveURL)
                passwordOnly.passwordRequired = true
                if password == nil {
                    passwordOnly.warnings.append("「\(name)」已加密，需要密码才能解压")
                } else {
                    passwordOnly.warnings.append("「\(name)」密码不正确，请重试")
                }
                return passwordOnly
            }
            let message: String
            if ext == "rar" || ext == "7z" {
                message = "系统工具无法解开「\(name)」（.\(ext)）。已保留压缩包，请用其他软件解开后再放入。\(detail.isEmpty ? "" : " " + detail)"
            } else {
                message = "无法解压「\(name)」：\(detail)。已改为直接放入压缩包。"
            }
            var fallback = archiveFiles(archiveURL)
            fallback.warnings.append(message)
            for index in fallback.files.indices {
                fallback.files[index].notice = "解压失败，将直接放入这个压缩包"
            }
            return fallback
        }

        var collected = collectTree(root: scratch, pathPrefix: "")
        collected.files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        collected.scratchDirectories = [scratch]
        if collected.files.isEmpty {
            // Expansion produced nothing usable: keep the archive so the drop is not lost.
            var fallback = archiveFiles(archiveURL)
            fallback.warnings.append("「\(name)」解开后没有可放入的文件，已改为直接放入压缩包。")
            for index in fallback.files.indices {
                fallback.files[index].notice = "解压后没有文件，将直接放入这个压缩包"
            }
            fallback.scratchDirectories = [scratch]
            return fallback
        }
        return collected
    }

    /// The archive as a single stored file. Used on password prompt, failure and success.
    private static func archiveFiles(_ archiveURL: URL) -> DropContents {
        let name = archiveURL.lastPathComponent
        guard let relative = SlotPath.normalize(name), !SlotPath.isHidden(relative) else {
            return DropContents(files: [], warnings: ["已跳过不安全的压缩包名：\(name)"], scratchDirectories: [])
        }
        return DropContents(
            files: [File(sourceURL: archiveURL, relativePath: relative, notice: nil, isOriginalArchive: true)],
            warnings: [],
            scratchDirectories: []
        )
    }

    private static func looksLikePasswordError(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("password")
            || lower.contains("passphrase")
            || lower.contains("encrypted")
            || lower.contains("crypt")
    }

    private static func collectTree(root: URL, pathPrefix: String) -> DropContents {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            options: []
        ) else {
            return DropContents(files: [], warnings: ["无法读取「\(root.lastPathComponent)」"], scratchDirectories: [])
        }

        var files: [File] = []
        var warnings: [String] = []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]

        while let item = enumerator.nextObject() as? URL {
            let itemName = item.lastPathComponent
            if itemName.hasPrefix(".") {
                enumerator.skipDescendants()
                continue
            }

            let values = try? item.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }

            guard let inside = relativePath(of: item, under: root) else {
                warnings.append("已跳过越界路径：\(item.lastPathComponent)")
                enumerator.skipDescendants()
                continue
            }
            let storedRaw = pathPrefix.isEmpty ? inside : pathPrefix + "/" + inside
            guard let stored = SlotPath.normalize(storedRaw), !SlotPath.isHidden(stored) else {
                warnings.append("已跳过不安全的路径：\(storedRaw)")
                enumerator.skipDescendants()
                continue
            }

            if values?.isDirectory == true {
                if FileKind.isExplodableFolder(item) {
                    continue
                }
                enumerator.skipDescendants()
                files.append(File(sourceURL: item, relativePath: stored, notice: nil))
                continue
            }

            if values?.isRegularFile == false {
                continue
            }
            files.append(File(sourceURL: item, relativePath: stored, notice: nil))
        }

        files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return DropContents(files: files, warnings: warnings, scratchDirectories: [])
    }

    private static func relativePath(of url: URL, under root: URL) -> String? {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        return relative.isEmpty ? nil : relative
    }

    @discardableResult
    private static func runProcess(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // bsdtar prompts on the terminal when an archive is encrypted. Give it a closed
        // stdin so it fails immediately with a passphrase error instead of hanging the app.
        let inputPipe = Pipe()
        process.standardInput = inputPipe
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = Pipe()
        try process.run()
        inputPipe.fileHandleForWriting.closeFile()
        // Large prepress archives can take well over 20 seconds. Wait until the tool
        // finishes, and only stop it if it is still running after 30 minutes.
        let deadline = Date().addingTimeInterval(30 * 60)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            Thread.sleep(forTimeInterval: 0.3)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw DropFailure(message: "解压超时，已停止。请稍后重试，或先在访达里解开压缩包。")
        }
        process.waitUntilExit()
        let errorText = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if process.terminationStatus != 0 {
            let tool = (executable as NSString).lastPathComponent
            let detail = errorText.isEmpty ? "\(tool) 退出码 \(process.terminationStatus)" : errorText
            throw DropFailure(message: detail)
        }
        return errorText
    }

    @discardableResult
    private static func runDitto(arguments: [String]) throws -> String {
        try runProcess("/usr/bin/ditto", arguments)
    }
}

private struct DropFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}
