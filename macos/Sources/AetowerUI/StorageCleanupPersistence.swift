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

    static func append(_ event: StorageCleanupAuditEvent) -> Bool {
        guard let url = auditURL(createDirectory: true),
              let data = try? JSONEncoder().encode(event)
        else { return false }
        var line = data
        line.append(0x0A)
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url)
        {
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                try handle.close()
                return true
            } catch {
                try? handle.close()
                return false
            }
        } else {
            do {
                try line.write(to: url, options: [.atomic])
                return true
            } catch {
                return false
            }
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

enum StorageTrackedTrashStore {
    private static let fileName = "storage-tracked-trash-v1.json"

    private static func loadItems(pruneMissing: Bool = true) -> [String: StorageTrackedTrashItem] {
        guard let url = storeURL(createDirectory: false),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([StorageTrackedTrashItem].self, from: data)
        else { return [:] }
        let items = Dictionary(uniqueKeysWithValues: decoded.map { ($0.originalPath, $0) })
        guard pruneMissing else { return items }
        let retained = items.filter { FileManager.default.fileExists(atPath: $0.value.trashPath) }
        if retained.count != items.count {
            saveItems(retained)
        }
        return retained
    }

    static func loadURLsByOriginalPath() -> [String: URL] {
        loadItems().mapValues { URL(fileURLWithPath: $0.trashPath) }
    }

    static func loadPendingBytes() -> UInt64 {
        loadItems().values.reduce(UInt64(0)) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.bytes)
            return overflow ? UInt64.max : sum
        }
    }

    static func upsert(originalPath: String, trashURL: URL, bytes: UInt64) {
        var items = loadItems(pruneMissing: false)
        items[originalPath] = StorageTrackedTrashItem(
            originalPath: originalPath,
            trashPath: trashURL.path,
            bytes: bytes,
            timestampMillis: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        saveItems(items)
    }

    static func remove(originalPath: String) {
        var items = loadItems(pruneMissing: false)
        items.removeValue(forKey: originalPath)
        saveItems(items)
    }

    static func clear() {
        saveItems([:])
    }

    static func reconcileExisting() -> (urls: [String: URL], pendingBytes: UInt64) {
        let items = loadItems(pruneMissing: true)
        let urls = items.mapValues { URL(fileURLWithPath: $0.trashPath) }
        let pendingBytes = items.values.reduce(UInt64(0)) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.bytes)
            return overflow ? UInt64.max : sum
        }
        return (urls, pendingBytes)
    }

    private static func saveItems(_ items: [String: StorageTrackedTrashItem]) {
        guard let url = storeURL(createDirectory: true) else { return }
        let payload = Array(items.values).sorted { $0.originalPath < $1.originalPath }
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    private static func storeURL(createDirectory: Bool) -> URL? {
        storageSupportFileURL(fileName: fileName, createDirectory: createDirectory)
    }
}
