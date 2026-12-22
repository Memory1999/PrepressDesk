import AppKit
import Foundation
import UniformTypeIdentifiers

/// Drag payload other Mac apps can import, plus a private token so a drop back into 印前台 still moves the asset.
enum FileDrag {
    static let internalType = "local.prepress.PrepressDesk.asset-move"

    static func makeProvider(fileURL: URL, internalToken: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = fileURL.lastPathComponent

        let content = contentType(of: fileURL)
        var registered: Set<String> = []

        func registerFile(_ typeIdentifier: String) {
            guard registered.insert(typeIdentifier).inserted else { return }
            let source = fileURL
            provider.registerFileRepresentation(
                forTypeIdentifier: typeIdentifier,
                fileOptions: .openInPlace,
                visibility: .all
            ) { completion in
                // coordinated: the destination should read the library file in place, not a /tmp copy.
                completion(source, true, nil)
                return nil
            }
        }

        registerFile(content.identifier)
        registerFile(UTType.fileURL.identifier)
        if !FileKind.isDirectory(fileURL), content != .data {
            registerFile(UTType.data.identifier)
        }

        provider.registerObject(fileURL as NSURL, visibility: .all)

        let token = Data(internalToken.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: internalType, visibility: .all) { completion in
            completion(token, nil)
            return nil
        }
        return provider
    }

    static func contentType(of url: URL) -> UTType {
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return type
        }
        if FileKind.isDirectory(url) {
            return .folder
        }
        if let type = UTType(filenameExtension: url.pathExtension) {
            return type
        }
        return .data
    }

    /// True when a destination can see a file URL or the file's own type.
    static func offersFile(_ provider: NSItemProvider, fileURL: URL) -> Bool {
        let types = provider.registeredTypeIdentifiers
        let fileUTI = contentType(of: fileURL).identifier
        if types.contains(UTType.fileURL.identifier) || types.contains(fileUTI) {
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return true
        }
        return provider.hasItemConformingToTypeIdentifier(fileUTI)
    }
}

/// Same-process map from a dragged library path to its move token.
/// Cleared only when the next drag starts, so an async drop can still read it.
enum InternalDragBoard {
    private(set) static var tokensByPath: [String: String] = [:]

    static func begin(_ pairs: [(URL, String)]) {
        var map: [String: String] = [:]
        for (url, token) in pairs {
            map[canonical(url)] = token
        }
        tokensByPath = map
    }

    static func token(for url: URL) -> String? {
        tokensByPath[canonical(url)]
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// File URL other apps can read, plus the private move token for a drop back into 印前台.
final class LibraryFileWriter: NSObject, NSPasteboardWriting {
    let url: URL
    let token: String

    init(url: URL, token: String) {
        self.url = url
        self.token = token
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = (url as NSURL).writableTypes(for: pasteboard)
        let tokenType = NSPasteboard.PasteboardType(FileDrag.internalType)
        if !types.contains(tokenType) {
            types.append(tokenType)
        }
        return types
    }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type.rawValue == FileDrag.internalType {
            return []
        }
        return (url as NSURL).writingOptions(forType: type, pasteboard: pasteboard)
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type.rawValue == FileDrag.internalType {
            return token
        }
        return (url as NSURL).pasteboardPropertyList(forType: type)
    }
}

enum FileDateText {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "y'年'M'月'd'日' HH:mm"
        return formatter
    }()

    static let missing = "—"

    static func string(from date: Date?) -> String {
        guard let date else { return missing }
        return formatter.string(from: date)
    }

    static func pair(at url: URL?) -> (created: String, modified: String) {
        guard let url else { return (missing, missing) }
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        let values = try? url.resourceValues(forKeys: keys)
        var created = values?.creationDate
        var modified = values?.contentModificationDate
        if created == nil || modified == nil {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            if created == nil {
                created = attributes?[.creationDate] as? Date
            }
            if modified == nil {
                modified = attributes?[.modificationDate] as? Date
            }
        }
        return (string(from: created), string(from: modified))
    }
}
