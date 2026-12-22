import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum AssetDrag {
    enum Payload {
        case file(jobID: UUID, assetID: UUID)
        case folder(jobID: UUID, slot: Slot, relativePath: String)

        var jobID: UUID {
            switch self {
            case .file(let jobID, _), .folder(let jobID, _, _):
                return jobID
            }
        }
    }

    static func fileToken(jobID: UUID, assetID: UUID) -> String {
        "asset|\(jobID.uuidString)|\(assetID.uuidString)"
    }

    static func folderToken(jobID: UUID, slot: Slot, relativePath: String) -> String {
        let encoded = relativePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath
        return "folder|\(jobID.uuidString)|\(slot.rawValue)|\(encoded)"
    }

    static func parse(_ raw: String) -> Payload? {
        let parts = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "|", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 3 else { return nil }
        if parts[0] == "asset", parts.count == 3,
           let jobID = UUID(uuidString: parts[1]),
           let assetID = UUID(uuidString: parts[2]) {
            return .file(jobID: jobID, assetID: assetID)
        }
        if parts[0] == "folder", parts.count == 4,
           let jobID = UUID(uuidString: parts[1]),
           let slot = Slot(rawValue: parts[2]) {
            let decoded = parts[3].removingPercentEncoding ?? parts[3]
            guard let relative = SlotPath.normalize(decoded) else { return nil }
            return .folder(jobID: jobID, slot: slot, relativePath: relative)
        }
        return nil
    }
}

enum DropReader {
    static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if let url = await fileURL(from: provider) {
                urls.append(url)
            }
        }
        return urls
    }

    static func plainText(from provider: NSItemProvider) async -> String? {
        let identifiers = [UTType.plainText.identifier, UTType.utf8PlainText.identifier]
        for identifier in identifiers where provider.hasItemConformingToTypeIdentifier(identifier) {
            if let text = await loadText(provider, identifier: identifier) {
                return text
            }
        }
        return nil
    }

    static func internalToken(from provider: NSItemProvider) async -> String? {
        let type = FileDrag.internalType
        let registered = provider.registeredTypeIdentifiers.contains(type)
        guard registered || provider.hasItemConformingToTypeIdentifier(type) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
            }
        }
    }

    static func isInternalAssetDrag(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        return providers.allSatisfy { provider in
            provider.registeredTypeIdentifiers.contains(FileDrag.internalType)
                || provider.hasItemConformingToTypeIdentifier(FileDrag.internalType)
        }
    }

    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || provider.registeredTypeIdentifiers.contains(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                continuation.resume(returning: url(from: item))
            }
        }
    }

    private static func loadText(_ provider: NSItemProvider, identifier: String) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                if let text = item as? String {
                    continuation.resume(returning: text)
                    return
                }
                if let data = item as? Data {
                    continuation.resume(returning: String(data: data, encoding: .utf8))
                    return
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private static func url(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let url = item as? NSURL { return url as URL }
        if let data = item as? Data {
            if let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
            if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = URL(string: text) {
                return url
            }
        }
        if let text = item as? String, let url = URL(string: text) { return url }
        return nil
    }
}
