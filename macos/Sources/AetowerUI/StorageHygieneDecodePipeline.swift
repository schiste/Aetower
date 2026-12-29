import AetowerBridge
import Foundation

struct PreparedStorageHygieneResult: Sendable {
    let report: StorageHygieneReportModel?
    let baseline: StorageHygieneBaselineModel?
    let rawJSON: String?
    let errorMessage: String?
    let payloadBytes: UInt64
    let decodeMillis: UInt64
    let cacheSaveMillis: UInt64
}

/// A stopped decoder cannot enqueue a late write. A commit already in progress
/// finishes both saves before a replacement scan can overwrite either one.
actor StorageScanCacheWriter {
    func commit(_ write: @Sendable () -> Void) {
        guard !Task.isCancelled else { return }
        write()
    }
}

enum StorageHygieneDecodePipeline {
    private static let writer = StorageScanCacheWriter()

    static func prepare(
        _ result: JsonQueryResult,
        roots: [String],
        maxDepth: UInt32,
        limit: UInt32,
        mode: String,
        saveCache: Bool,
        saveBaseline: Bool = true
    ) async -> PreparedStorageHygieneResult {
        guard let rawJSON = result.json else {
            return PreparedStorageHygieneResult(
                report: nil,
                baseline: nil,
                rawJSON: nil,
                errorMessage: result.errorMessage ?? "Storage hygiene scan failed.",
                payloadBytes: 0,
                decodeMillis: 0,
                cacheSaveMillis: 0
            )
        }

        let decodeStarted = ContinuousClock.now
        let decoder = AetowerJSON.snakeCaseDecoder()
        guard var report = try? decoder.decode(StorageHygieneReportModel.self, from: Data(rawJSON.utf8)) else {
            return PreparedStorageHygieneResult(
                report: nil,
                baseline: nil,
                rawJSON: rawJSON,
                errorMessage: "Storage hygiene scan could not be decoded.",
                payloadBytes: UInt64(rawJSON.utf8.count),
                decodeMillis: 0,
                cacheSaveMillis: 0
            )
        }
        let decodeMillis = durationMillis(decodeStarted.duration(to: .now))
        report.diagnostics.decodeMillis = decodeMillis
        report.volumeStates = StorageVolumeCapacityEnricher.enrich(report.volumeStates)
        let baseline = StorageHygieneBaselineModel(report: report)

        let cacheStarted = ContinuousClock.now
        let reportForCache = report
        await writer.commit {
            if saveCache {
                StorageHygieneReportCacheStore.save(
                    report: reportForCache,
                    rawJSON: rawJSON,
                    roots: roots,
                    maxDepth: maxDepth,
                    limit: limit,
                    mode: mode
                )
            }
            if saveBaseline {
                StorageHygieneBaselineStore.save(baseline)
            }
        }
        let cacheSaveMillis = durationMillis(cacheStarted.duration(to: .now))

        return PreparedStorageHygieneResult(
            report: report,
            baseline: baseline,
            rawJSON: rawJSON,
            errorMessage: nil,
            payloadBytes: UInt64(rawJSON.utf8.count),
            decodeMillis: decodeMillis,
            cacheSaveMillis: cacheSaveMillis
        )
    }

    private static func durationMillis(_ duration: Duration) -> UInt64 {
        let components = duration.components
        let seconds = max(components.seconds, 0)
        let millisFromAttoseconds = max(components.attoseconds, 0) / 1_000_000_000_000_000
        return UInt64(seconds) * 1000 + UInt64(millisFromAttoseconds)
    }
}
