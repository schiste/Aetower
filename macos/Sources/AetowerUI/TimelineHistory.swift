import AetowerBridge
import Foundation

enum TimelineHistory {
    private static let pageSize = 32
    private static let resultLimit = 25
    private static let historyLimit = 500 // Same newest rows as HistoryStore.load_range.

    static func recentlyFinished(
        bridge: EngineBridge, startMillis: UInt64, endMillis: UInt64, alivePIDs: Set<UInt32>
    ) async -> [FinishedProcessModel] {
        collect(alivePIDs: alivePIDs, loadPage: { before, limit in
            bridge.loadHistoryPageResult(
                startMillis: startMillis, endMillis: endMillis,
                beforeMillisExclusive: before, limit: limit
            )
        }, countRows: { before in
            if before == 0 { return 0 }
            return bridge.historyRangeSummary(
                startMillis: startMillis, endMillis: before.map { $0 - 1 } ?? endMillis
            )?.rangeCount
        })
    }

    static func collect(
        alivePIDs: Set<UInt32>,
        loadPage: (UInt64?, UInt32) -> HistoryPageLoadResult,
        countRows: (UInt64?) -> UInt64?
    ) -> [FinishedProcessModel] {
        var excluded = alivePIDs
        var finished: [FinishedProcessModel] = []
        var before: UInt64?
        var remaining = historyLimit
        var limit = pageSize
        while !Task.isCancelled {
            let page = loadPage(before, UInt32(limit))
            guard !Task.isCancelled else { return [] }
            guard page.errorMessage == nil else {
                NSLog("Aetower could not read recent process history")
                return []
            }
            let rows = page.snapshots
            if let before, let newest = rows.last, newest.capturedAtMillis >= before { return [] }
            guard rows.count <= limit,
                  zip(rows, rows.dropFirst()).allSatisfy({ $0.capturedAtMillis <= $1.capturedAtMillis })
            else { return [] }

            // Quarantine and missing payloads can shorten a page before the
            // window ends. Only then check the count and retry the remaining
            // legacy budget if a short page would hide older valid rows.
            if rows.count < limit, limit < remaining {
                guard let count = countRows(before) else {
                    NSLog("Aetower could not verify the recent history row count")
                    return []
                }
                guard !Task.isCancelled else { return [] }
                if count > rows.count {
                    limit = remaining
                    continue
                }
            }
            let finalPage = rows.count < limit || limit == remaining
            var end = rows.endIndex
            while end > 0 {
                let timestamp = rows[end - 1].capturedAtMillis
                var start = end - 1
                while start > 0, rows[start - 1].capturedAtMillis == timestamp { start -= 1 }
                // Pages arrive chronologically. Visit complete timestamps newest
                // first but retain the first observation of each PID within a tie.
                // A full page may split its oldest timestamp. Defer that group.
                if start == 0, !finalPage { break }
                for snapshot in rows[start..<end] {
                    append(snapshot, excluding: &excluded, to: &finished)
                    if finished.count == resultLimit { return finished }
                }
                end = start
            }
            if finalPage { return finished }
            if end == rows.endIndex {
                // A timestamp alone cannot page through an entire page of ties.
                limit = min(limit * 2, remaining)
            } else {
                before = rows[end].capturedAtMillis
                remaining -= rows.count - end
                limit = min(pageSize, remaining)
            }
        }
        return []
    }

    private static func append(
        _ snapshot: SystemSnapshot, excluding excluded: inout Set<UInt32>, to finished: inout [FinishedProcessModel]
    ) {
        for entity in snapshot.entities {
            for component in entity.components where component.kind != .adapterContext {
                guard let pid = component.processId, excluded.insert(pid).inserted else { continue }
                finished.append(FinishedProcessModel(
                    pid: pid,
                    name: component.title,
                    entityName: entity.displayName,
                    lastCpuPercent: component.cpuPercent,
                    lastMemoryBytes: component.memoryBytes,
                    user: component.user,
                    startTimeMillis: component.startTimeMillis,
                    lastSeenMillis: snapshot.capturedAtMillis
                ))
                if finished.count == resultLimit { return }
            }
        }
    }
}
