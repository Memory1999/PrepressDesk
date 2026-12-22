import CryptoKit
import Foundation

enum ContentHash {
    /// Lowercase hex SHA-256. Directories are hashed as packages: sorted relative paths plus bytes.
    static func sha256Hex(file url: URL) throws -> String {
        if try isDirectory(url) {
            return try hashPackage(at: url)
        }
        var hasher = SHA256()
        try streamFile(at: url, into: &hasher)
        return hex(hasher.finalize())
    }

    private static func isDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        if let isDirectory = values.isDirectory {
            return isDirectory
        }
        throw CocoaError(.fileReadUnknown)
    }

    private static func hashPackage(at root: URL) throws -> String {
        var hasher = SHA256()
        for file in try regularFiles(in: root) {
            let relative = relativePath(of: file, from: root)
            updatePrefixed(Data(relative.utf8), into: &hasher)
            let count = try byteCount(of: file)
            updateCount(count, into: &hasher)
            try streamFile(at: file, into: &hasher)
        }
        return hex(hasher.finalize())
    }

    private static func regularFiles(in root: URL) throws -> [URL] {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw CocoaError(.fileReadUnknown)
        }

        var files: [URL] = []
        for case let url as URL in enumerator {
            if url.lastPathComponent.hasPrefix(".") { continue }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { continue }
            if values.isRegularFile == true {
                files.append(url)
            }
        }
        files.sort { relativePath(of: $0, from: root) < relativePath(of: $1, from: root) }
        return files
    }

    private static func relativePath(of file: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        var relative = file.standardizedFileURL.resolvingSymlinksInPath().path
        if relative.hasPrefix(rootPath) {
            relative.removeFirst(rootPath.count)
        }
        while relative.hasPrefix("/") {
            relative.removeFirst()
        }
        return relative
    }

    private static func streamFile(at url: URL, into hasher: inout SHA256) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let chunk = try handle.read(upToCount: 1 << 20)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
    }

    private static func byteCount(of url: URL) throws -> UInt64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values.fileSize ?? 0)
    }

    private static func updatePrefixed(_ data: Data, into hasher: inout SHA256) {
        updateCount(UInt64(data.count), into: &hasher)
        hasher.update(data: data)
    }

    private static func updateCount(_ count: UInt64, into hasher: inout SHA256) {
        var value = count.littleEndian
        withUnsafeBytes(of: &value) { buffer in
            hasher.update(data: Data(buffer))
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
