@testable import AetowerUI
import XCTest

final class StorageHygieneModelsTests: XCTestCase {
    func testStorageFileSizeUsesFileUnitsAndClamps() {
        for value in [UInt64(0), 1024, .max] {
            XCTAssertEqual(storageFileSize(value), ByteCountFormatter.string(
                fromByteCount: Int64(clamping: value), countStyle: .file
            ))
        }
    }

    func testPeakDeltaNeverNegatesSignedMinimum() {
        XCTAssertEqual(storageFileSizeDelta(.min), storageFileSize(UInt64(Int64.max) + 1))
        XCTAssertEqual(storageFileSizeDelta(-1024), storageFileSize(1024))
        XCTAssertEqual(storageFileSizeDelta(0), storageFileSize(0))
        XCTAssertEqual(storageFileSizeDelta(1024), "+" + storageFileSize(1024))
    }

    func testStorageSituationPublicationTracksFreshMeasurementsAndDirtyEvents() throws {
        let initial = try storageSituation(
            capturedAtMillis: 10,
            snapshotUpdatedAtMillis: 10,
            latestEventId: 20
        )
        let remeasured = try storageSituation(
            capturedAtMillis: 11,
            snapshotUpdatedAtMillis: 11,
            latestEventId: 20
        )
        let refreshedOverlay = try storageSituation(
            capturedAtMillis: 10,
            snapshotUpdatedAtMillis: 11,
            latestEventId: 20
        )
        let newEvent = try storageSituation(
            capturedAtMillis: 10,
            snapshotUpdatedAtMillis: 10,
            latestEventId: 21
        )

        let initialSignature = AppState.storageSituationPublishSignature(initial)
        XCTAssertNotEqual(initialSignature, AppState.storageSituationPublishSignature(remeasured))
        XCTAssertNotEqual(initialSignature, AppState.storageSituationPublishSignature(refreshedOverlay))
        XCTAssertNotEqual(initialSignature, AppState.storageSituationPublishSignature(newEvent))
    }

    func testStorageSituationSurfacesExplicitScanState() throws {
        let situation = try storageSituation(
            capturedAtMillis: 10,
            snapshotUpdatedAtMillis: 10,
            latestEventId: 20
        )

        XCTAssertEqual(situation.requestedMode, "instant_cached")
        XCTAssertEqual(situation.servedMode, "instant_cached")
        XCTAssertEqual(situation.summaryScope, "situation_snapshot_partial")
        XCTAssertEqual(situation.coveragePercent, 0)
        XCTAssertTrue(situation.isPartialResult)
    }

    func testStorageVolumeCapacityEnricherReplacesStaleCapacityFacts() {
        let stale = StorageVolumeStateModel(
            path: "/",
            deviceId: 1,
            filesystemType: "apfs",
            totalBytes: 1,
            freeNowBytes: 1,
            availableBytes: 1,
            purgeableBytesEstimate: 0,
            importantUsageAvailableBytes: nil,
            opportunisticUsageAvailableBytes: nil,
            detail: "stale fixture"
        )

        let refreshed = StorageVolumeCapacityEnricher.enrich([stale])[0]

        XCTAssertGreaterThan(refreshed.totalBytes, 1)
        XCTAssertGreaterThan(refreshed.availableBytes, 1)
        XCTAssertEqual(refreshed.freeNowBytes, refreshed.availableBytes)
    }

    func testStorageMaintenanceTracksWorkInsteadOfPermanentCoverageState() throws {
        let summaries = try AetowerJSON.snakeCaseDecoder().decode(
            [StorageDirtyPathSummaryModel].self,
            from: Data("""
            [
              {"dirty_path_count": 0, "unknown_gap": false},
              {"dirty_path_count": 1, "unknown_gap": false},
              {"dirty_path_count": 0, "unknown_gap": true}
            ]
            """.utf8)
        )

        XCTAssertFalse(summaries[0].hasPendingMaintenance)
        XCTAssertTrue(summaries[1].hasPendingMaintenance)
        XCTAssertTrue(summaries[2].hasPendingMaintenance)
    }

    private func storageSituation(
        capturedAtMillis: UInt64,
        snapshotUpdatedAtMillis: UInt64,
        latestEventId: UInt64
    ) throws -> StorageSituationModel {
        try AetowerJSON.snakeCaseDecoder().decode(
            StorageSituationModel.self,
            from: Data("""
            {
              "captured_at_millis": \(capturedAtMillis),
              "requested_mode": "instant_cached",
              "served_mode": "instant_cached",
              "summary_scope": "situation_snapshot_partial",
              "coverage_percent": 0,
              "snapshot_updated_at_millis": \(snapshotUpdatedAtMillis),
              "cache_status": {
                "source": "test", "stale": false, "partial": false,
                "confidence": "measured", "confidence_score": 100,
                "message": ""
              },
              "storage_index_status": "ready",
              "roots": [],
              "dirty_paths": {
                "dirty_path_count": 1,
                "latest_dirty_millis": 9,
                "latest_event_id": \(latestEventId),
                "sample_paths": ["/tmp/example"],
                "unknown_gap": false
              },
              "summary": {
                "source_root_count": 0, "item_count": 0,
                "inventory_size_bytes": 0, "safely_reclaimable_now_bytes": 0,
                "maybe_reclaimable_bytes": 0, "review_required_bytes": 0,
                "dangerous_user_data_bytes": 0
              },
              "top_offenders": [],
              "ownership_breakdown": null,
              "volume_states": [],
              "caveats": []
            }
            """.utf8)
        )
    }

    func testStorageOwnershipBreakdownDecodesSnakeCaseJSON() throws {
        let rawJSON = """
        {
          "used_bytes": 1500,
          "attributed_bytes": 1000,
          "unattributed_bytes": 500,
          "reclaimable_bytes": 100,
          "measured_at_millis": 42,
          "confidence": "partial",
          "generation_id": 7,
          "classifier_version": 1,
          "generation_status": "complete",
          "buckets": [
            {
              "id": "other",
              "label": "Other",
              "bytes": 500,
              "reclaimable_bytes": 0,
              "source": "volume_residual",
              "confidence": "unattributed",
              "detail": "Protected or unclassified capacity.",
              "rank": 90,
              "state": "protected_or_unclassified"
            },
            {
              "id": "repositories",
              "label": "Repositories",
              "bytes": 400,
              "reclaimable_bytes": 40,
              "source": "repository_workspace_rollup+storage_index",
              "confidence": "measured",
              "detail": "Source trees and repository-local artifacts.",
              "rank": 20,
              "state": "classified",
              "measured_at_millis": 41,
              "sub_buckets": [
                { "id": "builds", "label": "Build & test", "bytes": 300 },
                { "id": "source", "label": "Source & other", "bytes": 100 }
              ]
            }
          ],
          "repository_artifacts": [
            {
              "id": "family:worktree:target",
              "path": "/Repositories/project-worktree/target",
              "relative_path": "target",
              "repository_root": "/Repositories/project-worktree",
              "repository_family_id": "family",
              "repository_family_root": "/Repositories/project",
              "repository_family_label": "project",
              "worktree": true,
              "kind": "rust-build",
              "label": "Rust builds",
              "physical_bytes": 300,
              "file_count": 10,
              "newest_modified_millis": 1,
              "newest_accessed_millis": 2,
              "last_activity_millis": 2,
              "activity_basis": "accessed",
              "inactivity_days": 730,
              "staleness": "archival",
              "staleness_score": 91,
              "stale_candidate": true,
              "reclaim_priority": 100,
              "evidence": ["Cargo marker", "Git ignored"],
              "confidence": "confirmed",
              "git_ignored": true,
              "git_tracked": false,
              "cleanup_tier": "rebuildable",
              "cleanup_allowed": true,
              "cleanup_blockers": [],
              "default_cleanup_action": "trash",
              "rebuild_instruction": "Run the owning Cargo workspace build or tests.",
              "estimated_rebuild_cost": "low"
            },
            {
              "id": "family:main:target",
              "path": "/Repositories/project/target",
              "relative_path": "target",
              "repository_root": "/Repositories/project",
              "repository_family_id": "family",
              "repository_family_root": "/Repositories/project",
              "repository_family_label": "project",
              "worktree": false,
              "kind": "rust-build",
              "label": "Rust builds",
              "physical_bytes": 600,
              "file_count": 20,
              "newest_modified_millis": 3,
              "evidence": ["Cargo marker"],
              "confidence": "ambiguous",
              "git_ignored": false,
              "git_tracked": true,
              "cleanup_tier": "review",
              "cleanup_allowed": false,
              "cleanup_blockers": ["Contains Git-tracked files."],
              "default_cleanup_action": "review",
              "rebuild_instruction": "Run the owning Cargo workspace build or tests.",
              "estimated_rebuild_cost": "low"
            }
          ]
        }
        """

        let breakdown = try AetowerJSON.snakeCaseDecoder().decode(
            StorageOwnershipBreakdownModel.self,
            from: Data(rawJSON.utf8)
        )

        XCTAssertTrue(breakdown.isUsable)
        XCTAssertEqual(breakdown.usedBytes, 1_500)
        XCTAssertEqual(breakdown.attributedBytes, 1_000)
        XCTAssertEqual(breakdown.unattributedBytes, 500)
        XCTAssertEqual(breakdown.generationId, 7)
        XCTAssertEqual(breakdown.classifierVersion, 1)
        XCTAssertEqual(breakdown.generationStatus, "complete")
        XCTAssertEqual(breakdown.stableBuckets.map(\.id), ["repositories", "other"])
        XCTAssertEqual(breakdown.stableBuckets.first?.reclaimableBytes, 40)
        XCTAssertEqual(breakdown.stableBuckets.first?.measuredAtMillis, 41)
        XCTAssertEqual(breakdown.stableBuckets.first?.subBuckets?.count, 2)
        XCTAssertEqual(breakdown.stableBuckets.first?.subBuckets?.first?.bytes, 300)
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.kind, "rust-build")
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.newestAccessedMillis, 2)
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.activityBasis, "accessed")
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.inactivityDays, 730)
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.staleness, "archival")
        XCTAssertTrue(breakdown.stableRepositoryArtifacts.first?.effectiveStaleCandidate == true)
        XCTAssertEqual(breakdown.stableRepositoryArtifacts.first?.effectiveReclaimPriority, 100)
        XCTAssertEqual(breakdown.repositoryArtifactKinds.first?.bytes, 900)
        XCTAssertEqual(breakdown.repositoryArtifactFamilies.first?.worktreeBytes, 300)
        XCTAssertEqual(breakdown.repositoryArtifactFamilies.first?.reclaimableBytes, 300)
        XCTAssertEqual(breakdown.repositoryArtifactFamilies.first?.bytes, 900)
        XCTAssertEqual(breakdown.repositoryArtifactFamilies.first?.artifacts.first?.physicalBytes, 300)
    }

    @MainActor
    func testStorageOpenWithMissingCacheDoesNotStartImplicitLoad() async throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-cache-miss-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        StorageRootChangeJournal.clearChangeStateForTesting()
        defer {
            StorageRootChangeJournal.clearChangeStateForTesting()
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let root = temporarySupportURL.appendingPathComponent("Repositories", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let state = AppState()
        state.ensureStorageHygieneScan(roots: [root.path])
        await state.storageDisplay.current?.value

        XCTAssertNil(state.storageHygieneReport)
        XCTAssertFalse(state.storageHygieneIsLoading)
        XCTAssertFalse(state.storageHygieneIsVerifyingCache)
        XCTAssertEqual(state.storageEstimateStatus.title, "Scan Needed")
    }

    @MainActor
    func testStorageDisplayLoadWithDirtyCacheDoesNotStartScan() async throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-cache-display-passive-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        StorageRootChangeJournal.clearChangeStateForTesting()
        defer {
            StorageRootChangeJournal.clearChangeStateForTesting()
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let rootURL = temporarySupportURL.appendingPathComponent("Repositories", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let rawJSON = Self.minimalStorageReportJSON(root: rootURL.path)
        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(rawJSON.utf8)
        )
        StorageHygieneReportCacheStore.save(
            report: report,
            rawJSON: rawJSON,
            roots: [rootURL.path],
            maxDepth: 5,
            limit: 80,
            mode: "deep_native"
        )
        StorageRootChangeJournal.recordChange(
            paths: [
                rootURL
                    .appendingPathComponent("Aetower")
                    .appendingPathComponent(".git")
                    .appendingPathComponent("objects")
                    .appendingPathComponent("aa")
                    .appendingPathComponent("changed")
                    .path,
            ]
        )

        let state = AppState()
        state.loadStorageForDisplay(roots: [rootURL.path])
        await state.storageDisplay.current?.value

        XCTAssertNotNil(state.storageHygieneReport)
        XCTAssertFalse(state.storageHygieneIsLoading)
        XCTAssertFalse(state.storageHygieneIsVerifyingCache)
        XCTAssertNil(state.storageScanJob)
    }

    func testStorageRootChangeJournalFiltersAndCoalescesNoise() {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-dirty-journal-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        StorageRootChangeJournal.clearChangeStateForTesting()
        defer {
            StorageRootChangeJournal.clearChangeStateForTesting()
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let repositoryRoot = temporarySupportURL
            .appendingPathComponent("Repositories")
            .appendingPathComponent("Aetower", isDirectory: true)
        let chromeRoot = temporarySupportURL
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Google")
            .appendingPathComponent("Chrome", isDirectory: true)
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        StorageRootChangeJournal.recordEvents([
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: temporarySupportURL
                    .appendingPathComponent("Library")
                    .appendingPathComponent("Application Support")
                    .appendingPathComponent("Aetower")
                    .appendingPathComponent("storage-index-v1.sqlite3-wal")
                    .path,
                eventId: 1,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: temporarySupportURL
                    .appendingPathComponent("Library")
                    .appendingPathComponent("Biome")
                    .appendingPathComponent("Streams")
                    .appendingPathComponent("event.db-wal")
                    .path,
                eventId: 2,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: temporarySupportURL
                    .appendingPathComponent("Library")
                    .appendingPathComponent("DuetExpertCenter")
                    .appendingPathComponent("people.db-shm")
                    .path,
                eventId: 3,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: temporarySupportURL
                    .appendingPathComponent("Library")
                    .appendingPathComponent("Preferences")
                    .appendingPathComponent("com.apple.finder.plist")
                    .path,
                eventId: 4,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: temporarySupportURL
                    .appendingPathComponent("Library")
                    .appendingPathComponent("AppleMediaServices")
                    .appendingPathComponent("Cookies.sqlitedb-wal")
                    .path,
                eventId: 5,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: repositoryRoot
                    .appendingPathComponent(".git")
                    .appendingPathComponent("objects")
                    .appendingPathComponent("aa")
                    .appendingPathComponent("changed")
                    .path,
                eventId: 6,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: chromeRoot
                    .appendingPathComponent("Default")
                    .appendingPathComponent("Sessions")
                    .appendingPathComponent("Session_1")
                    .path,
                eventId: 7,
                flags: nil,
                source: "test"
            ),
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis,
                path: repositoryRoot.appendingPathComponent(".DS_Store").path,
                eventId: 8,
                flags: nil,
                source: "test"
            ),
        ])

        XCTAssertEqual(
            Set(StorageRootChangeJournal.dirtyPaths()),
            Set([repositoryRoot.path, chromeRoot.path])
        )
    }

    func testStorageRootChangeJournalCompactsLedgerBurstsByDirtyPath() throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-dirty-ledger-compact-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        StorageRootChangeJournal.clearChangeStateForTesting()
        defer {
            StorageRootChangeJournal.clearChangeStateForTesting()
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let restoreRoot = temporarySupportURL
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("Chau7")
            .appendingPathComponent("TabRestoreBundles", isDirectory: true)
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let events = (0 ..< 128).map { index in
            StorageRootChangeEventRecord(
                timestampMillis: nowMillis + UInt64(index),
                path: restoreRoot
                    .appendingPathComponent("bundle-\(index)")
                    .appendingPathComponent("state.json")
                    .path,
                eventId: UInt64(10000 + index),
                flags: UInt64(index % 2),
                source: "test"
            )
        }

        StorageRootChangeJournal.recordEvents(events)
        StorageRootChangeJournal.flushPendingEventsForTesting()

        XCTAssertEqual(StorageRootChangeJournal.dirtyPaths(), [restoreRoot.path])
        let ledgerURL = try XCTUnwrap(
            storageSupportFileURL(fileName: "storage-fsevents.ndjson", createDirectory: false)
        )
        let lines = try String(contentsOf: ledgerURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)

        let data = try XCTUnwrap(String(lines[0]).data(using: .utf8))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["path"] as? String, restoreRoot.path)
        XCTAssertEqual((object["event_count"] as? NSNumber)?.uint64Value, 128)
        XCTAssertEqual((object["event_id"] as? NSNumber)?.uint64Value, 10127)
    }

    @MainActor
    func testMovedTrashReconciliationPreservesStartupCache() throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-cache-preserve-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        defer {
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let root = temporarySupportURL.appendingPathComponent("Repositories", isDirectory: true).path
        let rawJSON = Self.minimalStorageReportJSON(root: root)
        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(rawJSON.utf8)
        )
        StorageHygieneReportCacheStore.save(
            report: report,
            rawJSON: rawJSON,
            roots: [root],
            maxDepth: 5,
            limit: 80,
            mode: "deep_native"
        )

        let cacheURL = try XCTUnwrap(
            storageSupportFileURL(fileName: "storage-hygiene-report-cache-v1.json", createDirectory: false)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        let state = AppState()
        state.markStoragePathsMovedToTrash([root.appending("/target")], refresh: false)

        XCTAssertTrue(state.storagePathWasMovedToTrash(root.appending("/target")))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cacheURL.path),
            "Moving storage paths to Trash should not delete the startup cache before a replacement scan succeeds."
        )
    }

    func testDisplayCacheLoadsStaleSchemaForStartupPaint() throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-cache-display-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        defer {
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let root = temporarySupportURL.appendingPathComponent("Repositories", isDirectory: true).path
        let rawJSON = Self.minimalStorageReportJSON(root: root)
        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(rawJSON.utf8)
        )
        StorageHygieneReportCacheStore.save(
            report: report,
            rawJSON: rawJSON,
            roots: [root],
            maxDepth: 5,
            limit: 80,
            mode: "deep_native"
        )

        let cacheURL = try XCTUnwrap(
            storageSupportFileURL(fileName: "storage-hygiene-report-cache-v1.json", createDirectory: false)
        )
        var cacheRecord = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any]
        )
        cacheRecord["schemaVersion"] = 0
        let staleRecordData = try JSONSerialization.data(withJSONObject: cacheRecord)
        try staleRecordData.write(to: cacheURL, options: [.atomic])

        if case let .stale(reason) = StorageHygieneReportCacheStore.loadIfValid(roots: [root]) {
            XCTAssertEqual(reason, "cache schema changed")
        } else {
            XCTFail("Strict cache load should reject an old schema.")
        }

        guard case let .hit(display) = StorageHygieneReportCacheStore.loadForDisplay(roots: [root]) else {
            return XCTFail("Display cache load should still paint a stale-but-decodable report.")
        }
        XCTAssertTrue(display.isStale)
        XCTAssertEqual(display.staleReason, "cache schema changed")
        XCTAssertEqual(display.cache.report.capturedAtMillis, 1_782_860_000_000)
        XCTAssertEqual(display.cache.report.roots, [root])
    }

    private func withRepositoryCache(
        _ check: (String, StorageHygieneReportModel, URL, [String: Any]) throws -> Void
    ) throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = support.appendingPathComponent("Repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = StorageSupportDirectoryOverride.applicationSupportURL
        StorageSupportDirectoryOverride.applicationSupportURL = support
        defer {
            StorageSupportDirectoryOverride.applicationSupportURL = previous
            try? FileManager.default.removeItem(at: support)
        }
        let template = Self.minimalStorageReportJSON(root: root.path)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(template.utf8)) as? [String: Any])
        payload["repository_inventory"] = [[
            "id": "repo", "repo_root": root.path, "repo_name": "Repo", "discovered_root": root.path,
        ]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let report = try AetowerJSON.snakeCaseDecoder().decode(StorageHygieneReportModel.self, from: data)
        StorageHygieneReportCacheStore.save(
            report: report, rawJSON: String(decoding: data, as: UTF8.self), roots: [root.path], maxDepth: 5, limit: 80
        )
        let url = try XCTUnwrap(
            storageSupportFileURL(fileName: "storage-hygiene-report-cache-v1.json", createDirectory: false)
        )
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        try check(root.path, report, url, record)
    }

    func testDuplicateFingerprintCannotVerifyAnOtherwiseDisplayableReport() throws {
        try withRepositoryCache { root, report, url, record in
            let audit = { StorageHygieneReportCacheStore.auditRepositoryFingerprints(report: report, roots: [root]) }
            let initial = audit()
            XCTAssertEqual(initial.checkedRepositoryCount, 1)
            XCTAssertFalse(initial.hasChangedRepositories)
            XCTAssertNil(initial.unavailableReason)
            var ambiguous = record
            let fingerprints = try XCTUnwrap(record["repositories"] as? [[String: Any]])
            ambiguous["repositories"] = fingerprints + fingerprints
            try JSONSerialization.data(withJSONObject: ambiguous).write(to: url)
            let rejected = audit()
            XCTAssertEqual(rejected.checkedRepositoryCount, 0)
            XCTAssertNotNil(rejected.unavailableReason)
            guard case .stale = StorageHygieneReportCacheStore.loadIfValid(roots: [root]),
                  case let .hit(display) = StorageHygieneReportCacheStore.loadForDisplay(roots: [root])
            else { return XCTFail("Only the separately encoded report is displayable") }
            XCTAssertTrue(display.isStale)
            XCTAssertEqual(display.cache.report.repositoryInventory.count, 1)
        }
    }

    func testIncompatibleSchemasStayPreviewOnlyWithoutRewritingTheRecord() throws {
        try withRepositoryCache { root, report, url, record in
            XCTAssertEqual(record["schemaVersion"] as? Int, 6)
            for version in [5, 7] {
                var incompatible = record
                incompatible["schemaVersion"] = version
                let bytes = try JSONSerialization.data(withJSONObject: incompatible)
                try bytes.write(to: url)
                let audit = StorageHygieneReportCacheStore.auditRepositoryFingerprints(report: report, roots: [root])
                XCTAssertNotNil(audit.unavailableReason)
                guard case .stale = StorageHygieneReportCacheStore.loadIfValid(roots: [root]),
                      case let .hit(display) = StorageHygieneReportCacheStore.loadForDisplay(roots: [root])
                else { return XCTFail("A different schema requires refresh") }
                XCTAssertEqual(display.staleReason, "cache schema changed")
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
        }
    }

    func testAmbiguousReportsPreserveLastGoodCacheAndLiveSummariesKeepTheFirstSize() throws {
        try withRepositoryCache { root, _, url, record in
            let original = try Data(contentsOf: url)
            let raw = try XCTUnwrap(record["reportJson"] as? String)
            let base = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let inventory = try XCTUnwrap(base["repository_inventory"] as? [[String: Any]])
            let sizes: [[String: Any]] = [0, 42].map { size in
                [
                    "id": "footprint-\(size)", "repo_root": root, "repo_name": "Repo", "current_size_bytes": size,
                    "artifact_bytes": size, "item_count": 1, "growth_window": "", "caveats": [],
                ]
            }
            for (key, rows) in [("repository_inventory", inventory + inventory), ("repo_footprints", sizes)] {
                var payload = base
                payload[key] = rows
                let data = try JSONSerialization.data(withJSONObject: payload)
                let live = try AetowerJSON.snakeCaseDecoder().decode(StorageHygieneReportModel.self, from: data)
                let json = String(decoding: data, as: UTF8.self)
                try original.write(to: url)
                StorageHygieneReportCacheStore.save(report: live, rawJSON: json, roots: [root], maxDepth: 5, limit: 80)
                XCTAssertEqual(try Data(contentsOf: url), original)
                var corrupt = record
                corrupt["reportJson"] = json
                try JSONSerialization.data(withJSONObject: corrupt).write(to: url)
                guard case .miss = StorageHygieneReportCacheStore.loadForDisplay(roots: [root]) else {
                    return XCTFail("Ambiguous cached roots must never reach the dashboard")
                }
                if key == "repo_footprints" {
                    let summaries = RepositorySummaryBuilder.staticSummaries(
                        report: live, scorecardsByRoot: [:], projectForRoot: { _ in nil },
                        previousSizeByRoot: [:], baselineSizeByRoot: [:], hasBaseline: false
                    )
                    XCTAssertEqual(summaries.map(\.currentSizeBytes), [0])
                }
            }
        }
    }

    @MainActor
    func testPartialForensicReportDoesNotPublishVerifiedEstimate() throws {
        let temporarySupportURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("aetower-partial-forensic-\(UUID().uuidString)", isDirectory: true)
        StorageSupportDirectoryOverride.applicationSupportURL = temporarySupportURL
        defer {
            StorageSupportDirectoryOverride.applicationSupportURL = nil
            try? FileManager.default.removeItem(at: temporarySupportURL)
        }

        let root = temporarySupportURL.appendingPathComponent("Repositories", isDirectory: true).path
        let rawJSON = Self.minimalStorageReportJSON(
            root: root,
            requestedMode: "forensic_verified",
            servedMode: "forensic_partial",
            summaryScope: "scanned_roots_partial",
            coveragePercent: 0,
            scanMode: "forensic_partial",
            cachePartial: true,
            cacheMessage: "Forensic scan ended partial because a traversal budget stopped verification.",
            truncated: true
        )
        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(rawJSON.utf8)
        )
        let state = AppState()

        state.publishPreparedStorageHygieneResult(
            PreparedStorageHygieneResult(
                report: report,
                baseline: StorageHygieneBaselineModel(report: report),
                rawJSON: rawJSON,
                errorMessage: nil,
                payloadBytes: UInt64(rawJSON.utf8.count),
                decodeMillis: 0,
                cacheSaveMillis: 0
            )
        )

        XCTAssertEqual(report.cacheStatus.source, "live_scan")
        XCTAssertEqual(report.requestedMode, "forensic_verified")
        XCTAssertEqual(report.servedMode, "forensic_partial")
        XCTAssertEqual(report.summaryScope, "scanned_roots_partial")
        XCTAssertEqual(report.coveragePercent, 0)
        XCTAssertTrue(report.cacheStatus.partial)
        XCTAssertTrue(report.isPartialResult)
        XCTAssertEqual(state.storageEstimateStatus.confidence.rawValue, "partial")
        XCTAssertEqual(state.storageEstimateStatus.title, "Partial")
        XCTAssertTrue(state.storageEstimateStatus.detail.contains("Forensic scan ended partial"))
    }

    func testStorageReportSurfacesRequestedAndServedScanState() throws {
        let root = "/Users/example/Repositories"
        let rawJSON = Self.minimalStorageReportJSON(
            root: root,
            requestedMode: "deep_native",
            servedMode: "deep_partial",
            summaryScope: "scanned_roots_partial",
            coveragePercent: 73,
            scanMode: "deep_partial"
        )

        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(rawJSON.utf8)
        )

        XCTAssertEqual(report.requestedMode, "deep_native")
        XCTAssertEqual(report.servedMode, "deep_partial")
        XCTAssertEqual(report.summaryScope, "scanned_roots_partial")
        XCTAssertEqual(report.coveragePercent, 73)
        XCTAssertTrue(report.isPartialResult)
    }

    func testStorageReportDecodesCleanupLanes() throws {
        let root = "/Users/example"
        let json = """
        {
          "captured_at_millis": 1782860000000,
          "scan_duration_millis": 42,
          "scan_mode": "instant_cached",
          "summary": {
            "item_count": 1,
            "total_reclaimable_bytes": 1024,
            "safe_candidate_count": 0,
            "review_candidate_count": 1,
            "stale_candidate_count": 1,
            "scanned_directory_count": 1,
            "largest_item_path": "\(root)/.npm/_cacache",
            "largest_item_bytes": 1024,
            "attributed_repo_count": 0
          },
          "cleanup_tiers": [],
          "cleanup_lanes": [
            {
              "id": "npm-cache-cleanup",
              "title": "npm cache cleanup",
              "subtitle": "npm package cache is refetchable.",
              "lane_kind": "tool_cleanup",
              "safety": "review",
              "action_label": "Copy cleanup command",
              "command": "npm cache verify && npm cache clean --force",
              "estimated_reclaimable_bytes": 1024,
              "item_count": 1,
              "requires_admin": false,
              "requires_review": true,
              "can_stage_trash": false,
              "items": [
                {
                  "path": "\(root)/.npm/_cacache",
                  "display_name": "_cacache",
                  "kind": "npm-cache",
                  "cleanup_tier": "expensive",
                  "safety": "review",
                  "size_bytes": 1024,
                  "reason": "npm package cache.",
                  "next_step": "Use npm cleanup.",
                  "evidence": ["owning tool: npm"],
                  "cleanup_allowed": false,
                  "cleanup_blockers": ["Hardlinked content may still be referenced elsewhere."],
                  "default_cleanup_action": "manual_review"
                }
              ],
              "blockers": ["Hardlinked content may still be referenced elsewhere."],
              "caveats": ["Use the owning tool."]
            }
          ],
          "budget_guardrails": {
            "repo_growth_budget_bytes_per_day": 1048576,
            "repo_artifact_budget_bytes": 10485760,
            "total_artifact_budget_bytes": 20971520,
            "free_space_floor_bytes": 1073741824,
            "volume_pressure_floor_percent": 10,
            "warning_only_by_default": true,
            "auto_trash_safe_tier_enabled": false,
            "scheduled_scan_recommended": false,
            "scheduled_scan_interval_hours": 24,
            "status": "ok",
            "violations": [],
            "policies": [],
            "prevention_suggestions": []
          },
          "agent_hygiene": {
            "total_agent_artifact_bytes": 0,
            "week_agent_artifact_bytes": 0,
            "rebuildable_agent_bytes": 0,
            "rebuildable_agent_percent": 0,
            "week_rebuildable_agent_bytes": 0,
            "week_rebuildable_agent_percent": 0,
            "attributed_item_count": 0,
            "agent_count": 0,
            "agents": [],
            "caveats": []
          },
          "roots": ["\(root)"],
          "truncated": false,
          "caveats": []
        }
        """
        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(json.utf8)
        )
        XCTAssertEqual(report.cleanupLanes.count, 1)
        XCTAssertEqual(report.cleanupLanes[0].id, "npm-cache-cleanup")
        XCTAssertEqual(report.cleanupLanes[0].laneKind, "tool_cleanup")
        XCTAssertEqual(report.cleanupLanes[0].command, "npm cache verify && npm cache clean --force")
        XCTAssertFalse(report.cleanupLanes[0].canStageTrash)
        XCTAssertEqual(report.cleanupLanes[0].items.first?.path, "\(root)/.npm/_cacache")
    }

    func testRepositoryInventoryReportDecodesSnakeCaseJSON() throws {
        let json = """
        {
          "captured_at_millis": 1782860000000,
          "scan_duration_millis": 42,
          "roots": ["/Users/example/Repositories"],
          "repository_inventory": [
            {
              "id": "/Users/example/Repositories/Repo",
              "repo_root": "/Users/example/Repositories/Repo",
              "repo_name": "Repo",
              "discovered_root": "/Users/example/Repositories",
              "not_seen_in_latest_scan": true
            }
          ],
          "repository_inventory_complete": true,
          "repository_inventory_truncated": false,
          "repository_inventory_roots": ["/Users/example/Repositories"],
          "repository_inventory_partial_roots": [],
          "repository_inventory_coverage": [
            {
              "id": "/Users/example/Repositories",
              "label": "Repositories",
              "path": "/Users/example/Repositories",
              "status": "scanned",
              "permission_state": "readable",
              "detail": "Readable and scanned by the repository inventory pass.",
              "repository_count": 1,
              "scanned_directory_count": 12,
              "skipped_directory_count": 3,
              "truncated": false,
              "scanned": true
            }
          ],
          "truncated": false,
          "diagnostics": {
            "repository_walk_millis": 12,
            "git_millis": 30,
            "discovered_repository_count": 1,
            "scanned_directory_count": 12,
            "skipped_directory_count": 3
          }
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let report = try decoder.decode(RepositoryInventoryReportModel.self, from: Data(json.utf8))

        XCTAssertEqual(report.roots, ["/Users/example/Repositories"])
        XCTAssertEqual(report.repositoryInventory.first?.repoName, "Repo")
        XCTAssertEqual(report.repositoryInventory.first?.gitDirtyStatus, "unknown")
        XCTAssertEqual(report.repositoryInventory.first?.notSeenInLatestScan, true)
        XCTAssertTrue(report.repositoryInventoryComplete)
        XCTAssertFalse(report.repositoryInventoryTruncated)
        XCTAssertEqual(report.repositoryInventoryRoots, ["/Users/example/Repositories"])
        XCTAssertEqual(report.repositoryInventoryPartialRoots, [])
        XCTAssertEqual(report.repositoryInventoryCoverage.first?.repositoryCount, 1)
        XCTAssertEqual(report.diagnostics.discoveredRepositoryCount, 1)
        XCTAssertFalse(report.truncated)
    }

    func testRepositoryInventoryCoverageDecodesSnakeCaseJSON() throws {
        let json = """
        {
          "id": "/Users/example/Repositories",
          "label": "Repositories",
          "path": "/Users/example/Repositories",
          "status": "scanned",
          "permission_state": "readable",
          "detail": "Readable and scanned by the repository inventory pass.",
          "repository_count": 34,
          "scanned_directory_count": 128,
          "skipped_directory_count": 7,
          "truncated": false,
          "scanned": true
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let coverage = try decoder.decode(
            StorageRepositoryInventoryCoverageModel.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(coverage.id, "/Users/example/Repositories")
        XCTAssertEqual(coverage.label, "Repositories")
        XCTAssertEqual(coverage.status, "scanned")
        XCTAssertEqual(coverage.permissionState, "readable")
        XCTAssertEqual(coverage.repositoryCount, 34)
        XCTAssertEqual(coverage.scannedDirectoryCount, 128)
        XCTAssertEqual(coverage.skippedDirectoryCount, 7)
        XCTAssertFalse(coverage.truncated)
        XCTAssertTrue(coverage.scanned)
    }

    func testGrowthInsightsDecodeSnakeCaseJSON() throws {
        let json = """
        {
          "window_days": 30,
          "per_repo_rates": [
            {
              "scope": "/Users/example/Repositories/Aetower",
              "scope_kind": "repo",
              "repo_name": "Aetower",
              "window_days": 30,
              "total_delta_bytes": 83886080,
              "daily_rate_bytes": 20971520,
              "daily_rate_lower_bytes": 10485760,
              "daily_rate_upper_bytes": 31457280,
              "trend": "accelerating",
              "confidence": "medium",
              "volatility_percent": 40,
              "seasonal_pattern": "variable",
              "seasonal_peak_daily_bytes": 41943040,
              "day_bucket_count": 4
            }
          ],
          "per_root_rates": [
            {
              "scope": "/Users/example/Repositories",
              "scope_kind": "source_root",
              "total_delta_bytes": -1024,
              "daily_rate_bytes": -256,
              "trend": "shrinking",
              "day_bucket_count": 4
            }
          ],
          "volume_forecasts": [
            {
              "volume_path": "/",
              "free_now_bytes": 367001600,
              "available_bytes": 471859200,
              "purgeable_bytes_estimate": 104857600,
              "important_usage_available_bytes": 419430400,
              "opportunistic_usage_available_bytes": 524288000,
              "effective_available_bytes": 419430400,
              "daily_rate_bytes": 36700160,
              "daily_rate_lower_bytes": 26214400,
              "daily_rate_upper_bytes": 47185920,
              "days_to_full": 10.0,
              "days_to_full_lower_bound": 7.8,
              "days_to_full_upper_bound": 14.0,
              "days_to_effective_full": 11.4,
              "days_to_available_full": 12.9,
              "purgeable_cushion_days": 2.8,
              "cloud_daily_rate_bytes": 10485760,
              "cloud_growth_share_percent": 29,
              "volatility_percent": 55,
              "seasonal_pattern": "weekly-peak",
              "seasonal_peak_daily_bytes": 83886080,
              "confidence": "medium",
              "forecast_notes": ["Cloud-backed paths account for 29% of observed local growth."]
            }
          ],
          "since_last_scan": {
            "latest_scan_millis": 1782860000000,
            "appeared_count": 1,
            "appeared_total_bytes": 3145728,
            "appeared": [
              {
                "path": "/Users/example/Repositories/Aetower/target/f3.bin",
                "display_name": "f3.bin",
                "source_root": "/Users/example/Repositories",
                "kind": "rust-build",
                "cleanup_tier": "safe",
                "previous_cleanup_tier": "",
                "physical_bytes": 3145728,
                "delta_bytes": 3145728,
                "scan_millis": 1782860000000
              }
            ],
            "tier_changed_count": 1,
            "tier_changed": [
              {
                "path": "/Users/example/Repositories/Aetower/target/f1.bin",
                "display_name": "f1.bin",
                "source_root": "/Users/example/Repositories",
                "kind": "rust-build",
                "cleanup_tier": "review",
                "previous_cleanup_tier": "rebuildable",
                "physical_bytes": 4194304,
                "delta_bytes": 0,
                "scan_millis": 1782860000000
              }
            ],
            "disappeared": [],
            "disappeared_note": "Disappeared items are not cleanly derivable."
          }
        }
        """

        let insights = try AetowerJSON.snakeCaseDecoder().decode(
            StorageGrowthInsightsModel.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(insights.windowDays, 30)
        XCTAssertEqual(insights.perRepoRates.count, 1)
        XCTAssertEqual(insights.perRepoRates.first?.repoName, "Aetower")
        XCTAssertEqual(insights.perRepoRates.first?.dailyRateBytes, 20_971_520)
        XCTAssertEqual(insights.perRepoRates.first?.dailyRateLowerBytes, 10_485_760)
        XCTAssertEqual(insights.perRepoRates.first?.dailyRateUpperBytes, 31_457_280)
        XCTAssertEqual(insights.perRepoRates.first?.trend, "accelerating")
        XCTAssertEqual(insights.perRepoRates.first?.confidence, "medium")
        XCTAssertEqual(insights.perRepoRates.first?.seasonalPattern, "variable")
        XCTAssertEqual(insights.perRepoRates.first?.volatilityPercent, 40)
        XCTAssertEqual(insights.perRootRates.first?.trend, "shrinking")
        XCTAssertEqual(insights.perRootRates.first?.totalDeltaBytes, -1024)
        XCTAssertEqual(insights.volumeForecasts.first?.volumePath, "/")
        XCTAssertEqual(insights.volumeForecasts.first?.daysToFull ?? 0, 10.0, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.availableBytes, 471_859_200)
        XCTAssertEqual(insights.volumeForecasts.first?.purgeableBytesEstimate, 104_857_600)
        XCTAssertEqual(insights.volumeForecasts.first?.importantUsageAvailableBytes, 419_430_400)
        XCTAssertEqual(insights.volumeForecasts.first?.opportunisticUsageAvailableBytes, 524_288_000)
        XCTAssertEqual(insights.volumeForecasts.first?.effectiveAvailableBytes, 419_430_400)
        XCTAssertEqual(insights.volumeForecasts.first?.dailyRateLowerBytes, 26_214_400)
        XCTAssertEqual(insights.volumeForecasts.first?.dailyRateUpperBytes, 47_185_920)
        XCTAssertEqual(insights.volumeForecasts.first?.daysToFullLowerBound ?? 0, 7.8, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.daysToFullUpperBound ?? 0, 14.0, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.daysToEffectiveFull ?? 0, 11.4, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.daysToAvailableFull ?? 0, 12.9, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.purgeableCushionDays ?? 0, 2.8, accuracy: 0.001)
        XCTAssertEqual(insights.volumeForecasts.first?.cloudDailyRateBytes, 10_485_760)
        XCTAssertEqual(insights.volumeForecasts.first?.cloudGrowthSharePercent, 29)
        XCTAssertEqual(insights.volumeForecasts.first?.seasonalPattern, "weekly-peak")
        XCTAssertEqual(insights.volumeForecasts.first?.forecastNotes.count, 1)
        let diff = try XCTUnwrap(insights.sinceLastScan)
        XCTAssertEqual(diff.appearedCount, 1)
        XCTAssertEqual(diff.appeared.first?.displayName, "f3.bin")
        XCTAssertEqual(diff.tierChanged.first?.previousCleanupTier, "rebuildable")
        XCTAssertEqual(diff.tierChanged.first?.cleanupTier, "review")
        XCTAssertTrue(diff.disappeared.isEmpty)
        XCTAssertFalse(diff.disappearedNote.isEmpty)
    }

    func testGrowthInsightsDecodeMinimalEnvelopeWithDefaults() throws {
        let insights = try AetowerJSON.snakeCaseDecoder().decode(
            StorageGrowthInsightsModel.self,
            from: Data("{}".utf8)
        )

        XCTAssertEqual(insights.windowDays, 30)
        XCTAssertTrue(insights.perRepoRates.isEmpty)
        XCTAssertTrue(insights.perRootRates.isEmpty)
        XCTAssertTrue(insights.volumeForecasts.isEmpty)
        XCTAssertNil(insights.sinceLastScan)
    }

    func testColdDataDecodesSnakeCaseJSON() throws {
        let json = """
        {
          "bands": [
            {
              "id": "cold-1y",
              "label": "Untouched 365+ days",
              "min_age_days": 365,
              "item_count": 3,
              "total_bytes": 5242880,
              "top_items": [
                {
                  "id": "/Users/example/old.bin",
                  "path": "/Users/example/old.bin",
                  "display_name": "old.bin",
                  "kind": "large-file",
                  "safety": "safe",
                  "cleanup_tier": "safe",
                  "size_bytes": 5242880,
                  "size_truncated": false,
                  "stale": true,
                  "reason": "Cold file",
                  "recommendation": "Review before reclaim",
                  "command_hint": "du -sh '/Users/example/old.bin'",
                  "recommendation_score": 4.5,
                  "attribution": { "confidence": "low", "notes": [] }
                }
              ]
            },
            {
              "id": "cold-90d",
              "label": "Untouched 90-365 days",
              "min_age_days": 90,
              "max_age_days": 365,
              "item_count": 0,
              "total_bytes": 0,
              "top_items": []
            }
          ],
          "caveat": "Age uses max(accessed, modified)."
        }
        """

        let coldData = try AetowerJSON.snakeCaseDecoder().decode(
            StorageColdDataModel.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(coldData.bands.count, 2)
        XCTAssertEqual(coldData.bands.first?.minAgeDays, 365)
        XCTAssertNil(coldData.bands.first?.maxAgeDays)
        XCTAssertEqual(coldData.bands.first?.itemCount, 3)
        XCTAssertEqual(coldData.bands.first?.totalBytes, 5_242_880)
        XCTAssertEqual(coldData.bands.first?.topItems.first?.displayName, "old.bin")
        XCTAssertEqual(coldData.bands.first?.topItems.first?.recommendationScore ?? 0, 4.5, accuracy: 0.001)
        XCTAssertEqual(coldData.bands.last?.maxAgeDays, 365)
        XCTAssertFalse(coldData.caveat.isEmpty)
    }

    func testGrowthDeltaDecodesWriterIdentityFields() throws {
        let json = """
        {
          "bucket_millis": 1782860000000,
          "scan_millis": 1782860001000,
          "path": "/Users/example/Repositories/Aetower/target",
          "source_root": "/Users/example/Repositories",
          "repo_root": "/Users/example/Repositories/Aetower",
          "kind": "rust-build",
          "cleanup_tier": "rebuildable",
          "previous_physical_bytes": 0,
          "current_physical_bytes": 33554432,
          "delta_bytes": 33554432,
          "provider": "claude",
          "session_id": "chau7-tab-a",
          "tab_name": "aetower-fix",
          "chau7_session_id": "chau7-session-9",
          "writer_display": "Claude Code session chau7-tab-a in tab 'aetower-fix'",
          "attribution_confidence": "high",
          "attribution_confidence_score": 92,
          "attribution_ambiguous": false,
          "attribution_summary": "Single writer ledger record matched this growth window.",
          "attribution_evidence": []
        }
        """

        let delta = try AetowerJSON.snakeCaseDecoder().decode(
            StorageGrowthDeltaModel.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(delta.provider, "claude")
        XCTAssertEqual(delta.sessionId, "chau7-tab-a")
        XCTAssertEqual(delta.tabName, "aetower-fix")
        XCTAssertEqual(delta.chau7SessionId, "chau7-session-9")
        XCTAssertEqual(delta.writerDisplay, "Claude Code session chau7-tab-a in tab 'aetower-fix'")
        XCTAssertEqual(delta.deltaBytes, 33_554_432)
    }

    func testStorageReportDecodesDuplicateAndRedundancyGroups() throws {
        let json = """
        {
          "captured_at_millis": 1782860000000,
          "scan_duration_millis": 42,
          "scan_mode": "deep",
          "summary": {
            "item_count": 2,
            "total_reclaimable_bytes": 4096,
            "safe_candidate_count": 0,
            "review_candidate_count": 2,
            "stale_candidate_count": 0,
            "scanned_directory_count": 3,
            "largest_item_path": "/Users/example/Pictures/photo-a.png",
            "largest_item_bytes": 2048,
            "attributed_repo_count": 0
          },
          "cleanup_tiers": [],
          "budget_guardrails": {
            "repo_growth_budget_bytes_per_day": 1048576,
            "repo_artifact_budget_bytes": 10485760,
            "total_artifact_budget_bytes": 20971520,
            "free_space_floor_bytes": 1073741824,
            "volume_pressure_floor_percent": 10,
            "warning_only_by_default": true,
            "auto_trash_safe_tier_enabled": false,
            "scheduled_scan_recommended": false,
            "scheduled_scan_interval_hours": 24,
            "status": "ok",
            "violations": [],
            "policies": [],
            "prevention_suggestions": []
          },
          "agent_hygiene": {
            "total_agent_artifact_bytes": 0,
            "week_agent_artifact_bytes": 0,
            "rebuildable_agent_bytes": 0,
            "rebuildable_agent_percent": 0,
            "week_rebuildable_agent_bytes": 0,
            "week_rebuildable_agent_percent": 0,
            "attributed_item_count": 0,
            "agent_count": 0,
            "agents": [],
            "caveats": []
          },
          "duplicate_groups": [
            {
              "id": "image-ahash|abc",
              "candidate_key": "image-ahash:0000000000000abc:hamming<=4",
              "detector_kind": "image_similarity",
              "actionability": "review_only",
              "confidence_band": "high",
              "confirmed": false,
              "confidence_score": 82,
              "file_count": 2,
              "total_bytes": 4096,
              "reclaimable_bytes": 2048,
              "recommendation": "Quick Look side by side before cleanup.",
              "caveat": "PNG/JPEG thumbnail hash only.",
              "actions": {
                "can_reveal": true,
                "can_quick_look": true,
                "can_stage_cleanup": false,
                "requires_manual_review": true,
                "block_reason": "Similarity detector output is review-only; automatic cleanup staging is disabled."
              },
              "paths": [
                {
                  "path": "/Users/example/Pictures/photo-a.png",
                  "display_name": "photo-a.png",
                  "size_bytes": 2048,
                  "modified_millis": 1782860000001,
                  "cleanup_tier": "",
                  "safety": "review"
                },
                {
                  "path": "/Users/example/Pictures/photo-b.png",
                  "display_name": "photo-b.png",
                  "size_bytes": 2048,
                  "modified_millis": 1782860000002,
                  "cleanup_tier": "",
                  "safety": "review"
                }
              ]
            }
          ],
          "redundancy_groups": [
            {
              "id": "byte-duplicates|image-ahash|abc",
              "redundancy_class": "byte-duplicates",
              "title": "Potential duplicate files",
              "total_bytes": 4096,
              "reclaimable_bytes": 2048,
              "item_count": 2,
              "confidence_score": 82,
              "safety": "review",
              "recommendation": "Keep the canonical copy.",
              "caveat": "Review-only duplicate candidate.",
              "evidence": ["Duplicate candidate key: image-ahash:0000000000000abc:hamming<=4"],
              "actions": {
                "can_reveal": true,
                "can_quick_look": true,
                "can_stage_cleanup": false,
                "requires_manual_review": true,
                "block_reason": "Similarity detector output is review-only; automatic cleanup staging is disabled."
              },
              "items": [
                {
                  "path": "/Users/example/Pictures/photo-a.png",
                  "display_name": "photo-a.png",
                  "kind": "duplicate-file",
                  "size_bytes": 2048,
                  "logical_bytes": 2048,
                  "physical_bytes": 2048,
                  "cleanup_tier": "",
                  "safety": "review",
                  "role": "duplicate-candidate"
                },
                {
                  "path": "/Users/example/Pictures/photo-b.png",
                  "display_name": "photo-b.png",
                  "kind": "duplicate-file",
                  "size_bytes": 2048,
                  "logical_bytes": 2048,
                  "physical_bytes": 2048,
                  "cleanup_tier": "",
                  "safety": "review",
                  "role": "duplicate-candidate"
                }
              ]
            }
          ],
          "roots": ["/Users/example/Pictures"],
          "truncated": false,
          "caveats": []
        }
        """

        let report = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneReportModel.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(report.duplicateGroups.count, 1)
        let duplicateGroup = try XCTUnwrap(report.duplicateGroups.first)
        XCTAssertEqual(duplicateGroup.detectorKind.rawValue, "image_similarity")
        XCTAssertEqual(duplicateGroup.actionability.rawValue, "review_only")
        XCTAssertEqual(duplicateGroup.confidenceBand.rawValue, "high")
        XCTAssertEqual(duplicateGroup.confidenceScore, 82)
        XCTAssertEqual(duplicateGroup.recommendation, "Quick Look side by side before cleanup.")
        XCTAssertEqual(duplicateGroup.caveat, "PNG/JPEG thumbnail hash only.")
        XCTAssertTrue(duplicateGroup.actions.canReveal)
        XCTAssertTrue(duplicateGroup.actions.canQuickLook)
        XCTAssertFalse(duplicateGroup.actions.canStageCleanup)
        XCTAssertTrue(duplicateGroup.actions.requiresManualReview)
        XCTAssertEqual(
            duplicateGroup.actions.blockReason,
            "Similarity detector output is review-only; automatic cleanup staging is disabled."
        )
        XCTAssertEqual(duplicateGroup.paths.count, 2)
        XCTAssertEqual(duplicateGroup.paths.first?.displayName, "photo-a.png")
        XCTAssertEqual(duplicateGroup.paths.last?.modifiedMillis, 1_782_860_000_002)

        XCTAssertEqual(report.redundancyGroups.count, 1)
        let redundancyGroup = try XCTUnwrap(report.redundancyGroups.first)
        XCTAssertEqual(redundancyGroup.redundancyClass, "byte-duplicates")
        XCTAssertEqual(redundancyGroup.title, "Potential duplicate files")
        XCTAssertEqual(redundancyGroup.confidenceScore, 82)
        XCTAssertEqual(redundancyGroup.recommendation, "Keep the canonical copy.")
        XCTAssertEqual(redundancyGroup.caveat, "Review-only duplicate candidate.")
        XCTAssertEqual(redundancyGroup.evidence.count, 1)
        XCTAssertTrue(redundancyGroup.actions.canReveal)
        XCTAssertTrue(redundancyGroup.actions.canQuickLook)
        XCTAssertFalse(redundancyGroup.actions.canStageCleanup)
        XCTAssertTrue(redundancyGroup.actions.requiresManualReview)
        XCTAssertEqual(
            redundancyGroup.actions.blockReason,
            "Similarity detector output is review-only; automatic cleanup staging is disabled."
        )
        XCTAssertEqual(redundancyGroup.items.count, 2)
        XCTAssertEqual(redundancyGroup.items.first?.kind, "duplicate-file")
        XCTAssertEqual(redundancyGroup.items.first?.logicalBytes, 2048)
        XCTAssertEqual(redundancyGroup.items.last?.role, "duplicate-candidate")
    }

    func testItemDecodesRecommendationScoreAndDefaultsToZero() throws {
        let scoredJSON = """
        {
          "id": "/Users/example/target",
          "path": "/Users/example/target",
          "display_name": "target",
          "kind": "rust-build",
          "safety": "safe",
          "cleanup_tier": "safe",
          "size_bytes": 123,
          "size_truncated": false,
          "stale": false,
          "reason": "r",
          "recommendation": "r",
          "command_hint": "du",
          "recommendation_score": 6.25,
          "attribution": {
            "confidence": "high",
            "notes": [],
            "writer_display": "Claude Code session 3f2a in tab 'aetower-fix'"
          }
        }
        """
        let scored = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneItemModel.self,
            from: Data(scoredJSON.utf8)
        )
        XCTAssertEqual(scored.recommendationScore, 6.25, accuracy: 0.001)
        XCTAssertEqual(scored.attribution.writerDisplay, "Claude Code session 3f2a in tab 'aetower-fix'")

        let legacyJSON = """
        {
          "id": "/Users/example/target",
          "path": "/Users/example/target",
          "display_name": "target",
          "kind": "rust-build",
          "safety": "safe",
          "cleanup_tier": "safe",
          "size_bytes": 123,
          "size_truncated": false,
          "stale": false,
          "reason": "r",
          "recommendation": "r",
          "command_hint": "du",
          "attribution": { "confidence": "high", "notes": [] }
        }
        """
        let legacy = try AetowerJSON.snakeCaseDecoder().decode(
            StorageHygieneItemModel.self,
            from: Data(legacyJSON.utf8)
        )
        XCTAssertEqual(legacy.recommendationScore, 0)
        XCTAssertNil(legacy.attribution.writerDisplay)
    }

    private static func minimalStorageReportJSON(
        root: String,
        requestedMode: String? = nil,
        servedMode: String? = nil,
        summaryScope: String = "scanned_roots",
        coveragePercent: UInt8 = 100,
        scanMode: String = "deep_native",
        cachePartial: Bool = false,
        cacheMessage: String = "Fresh live scan completed within the configured budget.",
        truncated: Bool = false
    ) -> String {
        let effectiveRequestedMode = requestedMode ?? scanMode
        let effectiveServedMode = servedMode ?? scanMode
        return """
        {
          "captured_at_millis": 1782860000000,
          "scan_duration_millis": 42,
          "requested_mode": "\(effectiveRequestedMode)",
          "served_mode": "\(effectiveServedMode)",
          "summary_scope": "\(summaryScope)",
          "coverage_percent": \(coveragePercent),
          "scan_mode": "\(scanMode)",
          "cache_status": {
            "source": "live_scan",
            "stale": false,
            "partial": \(cachePartial ? "true" : "false"),
            "confidence": "\(cachePartial ? "medium" : "high")",
            "confidence_score": \(cachePartial ? 75 : 95),
            "latest_scan_millis": 1782860000000,
            "age_millis": 0,
            "message": "\(cacheMessage)"
          },
          "summary": {
            "item_count": 0,
            "total_reclaimable_bytes": 0,
            "safe_candidate_count": 0,
            "review_candidate_count": 0,
            "stale_candidate_count": 0,
            "scanned_directory_count": 1,
            "largest_item_path": null,
            "largest_item_bytes": 0,
            "attributed_repo_count": 0
          },
          "cleanup_tiers": [],
          "budget_guardrails": {
            "repo_growth_budget_bytes_per_day": 1048576,
            "repo_artifact_budget_bytes": 10485760,
            "total_artifact_budget_bytes": 20971520,
            "free_space_floor_bytes": 1073741824,
            "volume_pressure_floor_percent": 10,
            "warning_only_by_default": true,
            "auto_trash_safe_tier_enabled": false,
            "scheduled_scan_recommended": false,
            "scheduled_scan_interval_hours": 24,
            "status": "ok",
            "violations": [],
            "policies": [],
            "prevention_suggestions": []
          },
          "agent_hygiene": {
            "total_agent_artifact_bytes": 0,
            "week_agent_artifact_bytes": 0,
            "rebuildable_agent_bytes": 0,
            "rebuildable_agent_percent": 0,
            "week_rebuildable_agent_bytes": 0,
            "week_rebuildable_agent_percent": 0,
            "attributed_item_count": 0,
            "agent_count": 0,
            "agents": [],
            "caveats": []
          },
          "roots": ["\(root)"],
          "truncated": \(truncated ? "true" : "false"),
          "caveats": []
        }
        """
    }
}
