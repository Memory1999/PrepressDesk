import Foundation

/// Relative paths stored on a job asset. Components are separated by "/".
enum SlotPath {
    /// Returns a normalized relative path, or nil when it is absolute or escapes the slot.
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("\\") || trimmed.hasPrefix("~") { return nil }
        if trimmed.contains("\\") || trimmed.contains("\0") { return nil }
        if isWindowsDrive(trimmed) { return nil }

        var parts: [String] = []
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            let part = String(component)
            if part.isEmpty || part == "." || part == ".." { return nil }
            parts.append(part)
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "/")
    }

    static func isHidden(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    static func displayName(_ relativePath: String) -> String {
        (relativePath as NSString).lastPathComponent
    }

    /// Appends each component so "/" stays a directory separator.
    static func appending(_ relativePath: String, to root: URL) -> URL? {
        guard let normalized = normalize(relativePath) else { return nil }
        let url = normalized.split(separator: "/").reduce(root) { partial, part in
            partial.appendingPathComponent(String(part))
        }
        guard contains(url, root: root) else { return nil }
        return url
    }

    static func contains(_ url: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    private static func isWindowsDrive(_ path: String) -> Bool {
        guard path.count >= 2 else { return false }
        let scalars = Array(path.unicodeScalars)
        let first = scalars[0]
        let isLetter = (first >= "A" && first <= "Z") || (first >= "a" && first <= "z")
        return isLetter && scalars[1] == ":"
    }
}
