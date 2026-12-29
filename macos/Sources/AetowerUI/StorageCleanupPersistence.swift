import Foundation

struct StorageCleanupAuditEvent: Codable, Identifiable, Sendable {
    let id: String
    let timestampMillis: UInt64
    let action: String
    let path: String
    let detail: String
    let bytes: UInt64
    let cleanupTier: String?
    let safety: String?
    let blockers: [String]?
    let succeeded: Bool?
}

enum StorageCleanupAuditLog {
    private static let fileName = "storage-cleanup-audit.ndjson"

    static func append(
        _ event: StorageCleanupAuditEvent,
        to url: URL? = auditURL(createDirectory: false),
        open: (URL) throws -> FileHandle = { try FileHandle(forWritingTo: $0) }
    ) -> Bool {
        guard let url else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            var line = try JSONEncoder().encode(event)
            line.append(0x0A)
            let handle: FileHandle
            do {
                handle = try open(url)
            } catch let error as CocoaError where error.isMissingCleanupFile {
                // A concurrent creator must never have its log replaced.
                try line.write(to: url, options: .withoutOverwriting)
                return true
            }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            return true
        } catch {
            return false
        }
    }

    static func loadRecent(limit: Int = 40) -> [StorageCleanupAuditEvent] {
        guard let url = auditURL(createDirectory: false),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        let decoder = JSONDecoder()
        return text
            .split(separator: "\n")
            .suffix(limit)
            .reversed()
            .compactMap { line in
                try? decoder.decode(StorageCleanupAuditEvent.self, from: Data(line.utf8))
            }
    }

    private static func auditURL(createDirectory: Bool) -> URL? {
        storageSupportFileURL(fileName: fileName, createDirectory: createDirectory)
    }
}

private struct StorageTrackedTrashItem: Codable, Sendable {
    let originalPath: String
    let trashPath: String
    let bytes: UInt64
    let timestampMillis: UInt64
}

private extension CocoaError {
    var isMissingCleanupFile: Bool {
        code == .fileNoSuchFile || code == .fileReadNoSuchFile
    }
}

/// Keep Finder outcomes in memory even if the supporting JSON cannot be saved.
/// Pending changes are merged only after the previous records decode intact.
struct StorageTrackedTrashStore {
    enum Failure: Error {
        case unavailable
        case read(any Error)
        case write(any Error)

        var message: String {
            switch self {
            case .unavailable, .read:
                "Aetower couldn’t verify Trash tracking. Check the Aetower support folder and use Finder to review Trash."
            case .write:
                "Trash tracking couldn’t be saved. Check free space and permissions. You can still restore items in Finder."
            }
        }
    }

    private enum Change {
        case moved(StorageTrackedTrashItem)
        case removed(trashPath: String)
    }

    private let url: URL?
    private let write: (Data, URL) throws -> Void
    private var items: [String: StorageTrackedTrashItem] = [:]
    private var pending: [String: Change] = [:]

    init(
        url: URL? = storageSupportFileURL(fileName: "storage-tracked-trash-v1.json", createDirectory: false),
        write: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.url = url
        self.write = write
    }

    var urls: [String: URL] {
        items.mapValues { URL(fileURLWithPath: $0.trashPath) }
    }

    var pendingBytes: UInt64 {
        items.values.reduce(UInt64(0)) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.bytes)
            return overflow ? UInt64.max : sum
        }
    }

    mutating func upsert(originalPath: String, trashURL: URL, bytes: UInt64) {
        let item = StorageTrackedTrashItem(
            originalPath: originalPath,
            trashPath: trashURL.path,
            bytes: bytes,
            timestampMillis: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        items[originalPath] = item
        pending[originalPath] = .moved(item)
    }

    mutating func remove(originalPath: String, trashURL: URL) {
        guard items[originalPath]?.trashPath == trashURL.path else { return }
        items.removeValue(forKey: originalPath)
        pending[originalPath] = .removed(trashPath: trashURL.path)
    }

    mutating func synchronize(pruneMissing: Bool = false) throws(Failure) {
        guard let url else { throw .unavailable }
        do {
            var stored = try Self.loadItems(from: url)
            for (path, change) in pending {
                switch change {
                case let .moved(item):
                    stored[path] = item
                case let .removed(trashPath):
                    if stored[path]?.trashPath == trashPath { stored.removeValue(forKey: path) }
                }
            }
            if pruneMissing {
                for (path, item) in stored {
                    do {
                        _ = try FileManager.default.attributesOfItem(atPath: item.trashPath)
                    } catch let error as CocoaError where error.isMissingCleanupFile {
                        stored.removeValue(forKey: path)
                        pending[path] = .removed(trashPath: item.trashPath)
                    }
                }
            }
            items = stored
        } catch {
            throw .read(error)
        }

        guard !pending.isEmpty else { return }
        do {
            let payload = items.values.sorted { $0.originalPath < $1.originalPath }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try write(JSONEncoder().encode(payload), url)
            pending.removeAll()
        } catch {
            throw .write(error)
        }
    }

    private static func loadItems(from url: URL) throws -> [String: StorageTrackedTrashItem] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.isMissingCleanupFile {
            return [:]
        }
        let decoded = try JSONDecoder().decode([StorageTrackedTrashItem].self, from: data)
        var items: [String: StorageTrackedTrashItem] = [:]
        for item in decoded {
            guard items.updateValue(item, forKey: item.originalPath) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return items
    }
}
