//! Installation and migrations of the private storage index.
use super::*;

// Both the published index and a private generation store exactly these
// file facts. Their keys and staging-only columns intentionally differ.
// Expand at compile time so opening a reader allocates no SQL buffers.
macro_rules! indexed_file_columns {
    () => {
        "                device INTEGER NOT NULL,
                inode INTEGER NOT NULL,
                file_id TEXT NOT NULL,
                source_root TEXT NOT NULL,
                repo_root TEXT,
                kind TEXT NOT NULL,
                storage_role TEXT NOT NULL,
                safety TEXT NOT NULL,
                cleanup_tier TEXT NOT NULL,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                modified_millis INTEGER,
                changed_millis INTEGER,
                accessed_millis INTEGER,
                birth_millis INTEGER,
                is_directory INTEGER NOT NULL,
                entries INTEGER NOT NULL,
                truncated INTEGER NOT NULL,
                last_scan_millis INTEGER NOT NULL"
    };
}

impl StorageSizeIndex {
    pub(super) fn prepare_schema(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA synchronous=NORMAL;
             CREATE TABLE IF NOT EXISTS storage_index_meta (
                key TEXT PRIMARY KEY,
                value INTEGER NOT NULL
             );",
        )?;
        connection.execute(
            "INSERT OR IGNORE INTO storage_index_meta (key, value) VALUES ('schema_version', ?1)",
            [STORAGE_INDEX_SCHEMA_VERSION],
        )?;
        let current_version = || {
            connection.query_row(
                "SELECT value FROM storage_index_meta WHERE key = 'schema_version'",
                [],
                |row| row.get::<_, i64>(0),
            )
        };
        if current_version()? == STORAGE_INDEX_SCHEMA_VERSION {
            return Self::install_index_schema(connection);
        }

        // Recheck after acquiring the writer. Two openers must not reset the
        // same generation twice, or expose a version without its tables.
        let migration = rusqlite::Transaction::new_unchecked(
            connection,
            rusqlite::TransactionBehavior::Immediate,
        )?;
        if current_version()? != STORAGE_INDEX_SCHEMA_VERSION {
            migration.execute_batch(
                "DROP TABLE IF EXISTS storage_size_index;
                 DROP TABLE IF EXISTS storage_file_index;
                 DROP TABLE IF EXISTS storage_growth_delta;
                 DROP TABLE IF EXISTS storage_growth_rollup;
                 DROP TABLE IF EXISTS storage_index_summary;
                 DROP TABLE IF EXISTS storage_top_offender;
                 DROP TABLE IF EXISTS storage_scan_generation_stage_size;
                 DROP TABLE IF EXISTS storage_scan_generation_stage_file;
                 DROP TABLE IF EXISTS storage_scan_generation_stage_fingerprint;
                 DROP TABLE IF EXISTS storage_scan_generation;",
            )?;
            migration.execute(
                "UPDATE storage_index_meta SET value = ?1 WHERE key = 'schema_version'",
                [STORAGE_INDEX_SCHEMA_VERSION],
            )?;
        }
        Self::install_index_schema(&migration)?;
        migration.commit()
    }

    fn install_index_schema(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(concat!(
            "CREATE TABLE IF NOT EXISTS storage_size_index (
                path TEXT PRIMARY KEY,
                device INTEGER NOT NULL,
                inode INTEGER NOT NULL,
                modified_millis INTEGER NOT NULL,
                changed_millis INTEGER NOT NULL,
                kind TEXT NOT NULL,
                repo_root TEXT,
                size_bytes INTEGER NOT NULL,
                allocated_bytes INTEGER NOT NULL,
                entries INTEGER NOT NULL,
                truncated INTEGER NOT NULL,
                last_scan_millis INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS storage_file_index (
                path TEXT PRIMARY KEY,
",
            indexed_file_columns!(),
            "
             );
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_source
                ON storage_file_index(source_root, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_repo
                ON storage_file_index(repo_root, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_last_scan
                ON storage_file_index(last_scan_millis);
             CREATE TABLE IF NOT EXISTS storage_growth_delta (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                bucket_millis INTEGER NOT NULL,
                scan_millis INTEGER NOT NULL,
                path TEXT NOT NULL,
                source_root TEXT NOT NULL,
                repo_root TEXT,
                kind TEXT NOT NULL,
                cleanup_tier TEXT NOT NULL,
                previous_physical_bytes INTEGER NOT NULL,
                current_physical_bytes INTEGER NOT NULL,
                delta_bytes INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_growth_delta_bucket
                ON storage_growth_delta(bucket_millis DESC, delta_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_growth_delta_path
                ON storage_growth_delta(path, bucket_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_growth_rollup (
                granularity TEXT NOT NULL,
                bucket_millis INTEGER NOT NULL,
                source_root TEXT NOT NULL,
                repo_root TEXT NOT NULL,
                kind TEXT NOT NULL,
                cleanup_tier TEXT NOT NULL,
                total_delta_bytes INTEGER NOT NULL,
                positive_delta_bytes INTEGER NOT NULL,
                negative_delta_bytes INTEGER NOT NULL,
                changed_path_count INTEGER NOT NULL,
                max_abs_delta_bytes INTEGER NOT NULL,
                updated_at_millis INTEGER NOT NULL,
                PRIMARY KEY (
                    granularity, bucket_millis, source_root, repo_root, kind, cleanup_tier
                )
             );
             CREATE INDEX IF NOT EXISTS idx_storage_growth_rollup_scope
                ON storage_growth_rollup(granularity, bucket_millis, source_root, repo_root);
             CREATE TABLE IF NOT EXISTS storage_index_summary (
                source_root TEXT PRIMARY KEY,
                captured_at_millis INTEGER NOT NULL,
                item_count INTEGER NOT NULL,
                inventory_size_bytes INTEGER NOT NULL,
                safe_reclaimable_bytes INTEGER NOT NULL,
                maybe_reclaimable_bytes INTEGER NOT NULL,
                review_required_bytes INTEGER NOT NULL,
                dangerous_user_data_bytes INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS storage_top_offender (
                source_root TEXT NOT NULL,
                path TEXT NOT NULL,
                kind TEXT NOT NULL,
                cleanup_tier TEXT NOT NULL,
                physical_bytes INTEGER NOT NULL,
                recommendation_score REAL NOT NULL DEFAULT 0,
                last_scan_millis INTEGER NOT NULL,
                PRIMARY KEY (source_root, path)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_top_offender_rank
                ON storage_top_offender(source_root, recommendation_score DESC, physical_bytes DESC);
             CREATE TABLE IF NOT EXISTS storage_repository_inventory_cache (
                repo_root TEXT PRIMARY KEY,
                discovered_root TEXT NOT NULL,
                git_config_fingerprint TEXT NOT NULL,
                git_index_fingerprint TEXT NOT NULL,
                repository_fingerprint TEXT NOT NULL DEFAULT '',
                first_seen_millis INTEGER NOT NULL,
                last_seen_millis INTEGER NOT NULL,
                last_scan_millis INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_repository_inventory_cache_root
                ON storage_repository_inventory_cache(discovered_root, last_seen_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_scan_job_state (
                job_id TEXT PRIMARY KEY,
                signature TEXT NOT NULL,
                volume_key TEXT NOT NULL,
                roots_json TEXT NOT NULL,
                dirty_paths_json TEXT NOT NULL,
                max_depth INTEGER NOT NULL,
                limit_count INTEGER NOT NULL,
                mode TEXT NOT NULL,
                throttle_hint TEXT NOT NULL,
                status TEXT NOT NULL,
                progress_json TEXT NOT NULL,
                started_at_millis INTEGER NOT NULL,
                updated_at_millis INTEGER NOT NULL,
                completed_at_millis INTEGER,
                result_available INTEGER NOT NULL DEFAULT 0,
                resume_available INTEGER NOT NULL DEFAULT 0,
                persisted_at_millis INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_scan_job_state_signature
                ON storage_scan_job_state(signature, updated_at_millis DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_scan_job_state_status
                ON storage_scan_job_state(status, updated_at_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_dirty_path (
                path TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                flags INTEGER NOT NULL DEFAULT 0,
                last_event_id INTEGER,
                first_seen_millis INTEGER NOT NULL,
                last_seen_millis INTEGER NOT NULL,
                event_count INTEGER NOT NULL DEFAULT 1,
                status TEXT NOT NULL DEFAULT 'dirty',
                last_error TEXT,
                deferred_at_millis INTEGER
             );
             CREATE INDEX IF NOT EXISTS idx_storage_dirty_path_status
                ON storage_dirty_path(status, last_seen_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_event_cursor (
                source TEXT PRIMARY KEY,
                last_event_id INTEGER,
                updated_at_millis INTEGER NOT NULL,
                status TEXT NOT NULL,
                detail TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS storage_unknown_gap (
                root_path TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                reason TEXT NOT NULL,
                first_seen_millis INTEGER NOT NULL,
                last_seen_millis INTEGER NOT NULL,
                last_event_id INTEGER,
                unresolved INTEGER NOT NULL DEFAULT 1
             );
             CREATE INDEX IF NOT EXISTS idx_storage_unknown_gap_unresolved
                ON storage_unknown_gap(unresolved, last_seen_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_path_fingerprint (
                path TEXT PRIMARY KEY,
                fingerprint BLOB NOT NULL,
                source TEXT NOT NULL,
                measured_at_millis INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_path_fingerprint_measured
                ON storage_path_fingerprint(measured_at_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_situation_snapshot (
                root_key TEXT PRIMARY KEY,
                roots_json TEXT NOT NULL,
                captured_at_millis INTEGER NOT NULL,
                updated_at_millis INTEGER NOT NULL,
                source TEXT NOT NULL,
                item_count INTEGER NOT NULL,
                inventory_size_bytes INTEGER NOT NULL,
                safely_reclaimable_now_bytes INTEGER NOT NULL,
                dirty_path_count INTEGER NOT NULL,
                snapshot_json TEXT NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_situation_snapshot_updated
                ON storage_situation_snapshot(updated_at_millis DESC);"))?;
        Self::ensure_repository_inventory_cache_columns(connection)?;
        Self::ensure_storage_file_index_columns(connection)?;
        Self::ensure_storage_file_index_page_indexes(connection)?;
        Self::ensure_storage_growth_delta_indexes(connection)?;
        Self::ensure_storage_growth_rollups(connection)?;
        Self::ensure_storage_dirty_path_columns(connection)?;
        dirty_revision::install(connection)?;
        Self::ensure_materialized_storage_index_schema(connection)?;
        Self::ensure_repository_artifact_columns(connection)?;
        Self::ensure_storage_scan_generation_schema(connection)?;
        Self::ensure_storage_measurement_job_columns(connection)?;
        Ok(())
    }

    /// Additive DDL only (no `schema_version` bump): index-generation lookups
    /// and the per-flush retention DELETE both key on `scan_millis`, which the
    /// original schema never indexed — each was a full table scan once the
    /// growth-delta table grew past a few hundred thousand rows. The covering
    /// aggregation index serves the growth-insight queries (windowed
    /// SUM/GROUP BY over scope with a roots predicate on `path`) without
    /// touching table rows; without it every insight query re-scanned the full
    /// table per report build.
    fn ensure_storage_growth_delta_indexes(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_storage_growth_delta_scan
                ON storage_growth_delta(scan_millis);
             CREATE INDEX IF NOT EXISTS idx_storage_growth_delta_agg
                ON storage_growth_delta(bucket_millis, repo_root, source_root, path, delta_bytes);",
        )
    }

    /// One-time additive migration for indexes created before rollups existed.
    /// This must run before budget enforcement can prune raw path deltas.
    fn ensure_storage_growth_rollups(connection: &Connection) -> rusqlite::Result<()> {
        let existing_rollups: i64 =
            connection.query_row("SELECT COUNT(*) FROM storage_growth_rollup", [], |row| {
                row.get(0)
            })?;
        if existing_rollups > 0 {
            return Ok(());
        }
        let existing_deltas: i64 =
            connection.query_row("SELECT COUNT(*) FROM storage_growth_delta", [], |row| {
                row.get(0)
            })?;
        if existing_deltas == 0 {
            return Ok(());
        }
        connection.execute_batch(&format!(
            "INSERT OR IGNORE INTO storage_growth_rollup (
                granularity, bucket_millis, source_root, repo_root, kind, cleanup_tier,
                total_delta_bytes, positive_delta_bytes, negative_delta_bytes,
                changed_path_count, max_abs_delta_bytes, updated_at_millis
             )
             SELECT 'hour', bucket_millis, source_root, COALESCE(repo_root, ''), kind,
                    cleanup_tier, COALESCE(SUM(delta_bytes), 0),
                    COALESCE(SUM(CASE WHEN delta_bytes > 0 THEN delta_bytes ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN delta_bytes < 0 THEN delta_bytes ELSE 0 END), 0),
                    COUNT(*), COALESCE(MAX(ABS(delta_bytes)), 0), COALESCE(MAX(scan_millis), 0)
             FROM storage_growth_delta
             GROUP BY bucket_millis, source_root, COALESCE(repo_root, ''), kind, cleanup_tier;
             INSERT OR IGNORE INTO storage_growth_rollup (
                granularity, bucket_millis, source_root, repo_root, kind, cleanup_tier,
                total_delta_bytes, positive_delta_bytes, negative_delta_bytes,
                changed_path_count, max_abs_delta_bytes, updated_at_millis
             )
             SELECT 'day', (scan_millis / {DAY_MILLIS}) * {DAY_MILLIS}, source_root,
                    COALESCE(repo_root, ''), kind, cleanup_tier,
                    COALESCE(SUM(delta_bytes), 0),
                    COALESCE(SUM(CASE WHEN delta_bytes > 0 THEN delta_bytes ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN delta_bytes < 0 THEN delta_bytes ELSE 0 END), 0),
                    COUNT(*), COALESCE(MAX(ABS(delta_bytes)), 0), COALESCE(MAX(scan_millis), 0)
             FROM storage_growth_delta
            GROUP BY (scan_millis / {DAY_MILLIS}) * {DAY_MILLIS}, source_root,
                      COALESCE(repo_root, ''), kind, cleanup_tier;",
        ))
    }

    /// Additive normalized materialized-view schema. The legacy
    /// `storage_file_index` table remains the compatibility write/read source
    /// while these tables become the future query surface.
    fn ensure_materialized_storage_index_schema(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(
            "CREATE TABLE IF NOT EXISTS storage_path (
                path TEXT PRIMARY KEY,
                parent_path TEXT NOT NULL,
                name TEXT NOT NULL,
                device INTEGER NOT NULL,
                inode INTEGER NOT NULL,
                file_id TEXT NOT NULL,
                source_root TEXT NOT NULL,
                repo_root TEXT,
                path_kind TEXT NOT NULL,
                artifact_kind TEXT NOT NULL,
                storage_role TEXT NOT NULL,
                safety TEXT NOT NULL,
                cleanup_tier TEXT NOT NULL,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                modified_millis INTEGER,
                changed_millis INTEGER,
                accessed_millis INTEGER,
                birth_millis INTEGER,
                entries INTEGER NOT NULL,
                truncated INTEGER NOT NULL,
                recommendation_score REAL NOT NULL DEFAULT 0,
                last_measured_millis INTEGER NOT NULL,
                last_event_id INTEGER,
                confidence TEXT NOT NULL DEFAULT 'indexed',
                stale INTEGER NOT NULL DEFAULT 0,
                partial INTEGER NOT NULL DEFAULT 0,
                source TEXT NOT NULL DEFAULT 'storage_file_index'
             );
             CREATE INDEX IF NOT EXISTS idx_storage_path_source
                ON storage_path(source_root, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_path_parent
                ON storage_path(parent_path, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_path_repo
                ON storage_path(repo_root, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_path_rank
                ON storage_path(recommendation_score DESC, physical_bytes DESC, path);
             CREATE INDEX IF NOT EXISTS idx_storage_path_measured
                ON storage_path(last_measured_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_directory_rollup (
                path TEXT PRIMARY KEY,
                source_root TEXT NOT NULL,
                repo_root TEXT,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                child_count INTEGER NOT NULL,
                recursive_entry_count INTEGER NOT NULL,
                truncated INTEGER NOT NULL,
                last_measured_millis INTEGER NOT NULL,
                confidence TEXT NOT NULL DEFAULT 'indexed',
                partial INTEGER NOT NULL DEFAULT 0,
                source TEXT NOT NULL DEFAULT 'storage_file_index'
             );
             CREATE INDEX IF NOT EXISTS idx_storage_directory_rollup_source
                ON storage_directory_rollup(source_root, physical_bytes DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_directory_rollup_repo
                ON storage_directory_rollup(repo_root, physical_bytes DESC);
             CREATE TABLE IF NOT EXISTS storage_repository_workspace_rollup (
                root_path TEXT PRIMARY KEY,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                entry_count INTEGER NOT NULL,
                repository_count INTEGER NOT NULL,
                measured_at_millis INTEGER NOT NULL,
                duration_millis INTEGER NOT NULL,
                complete INTEGER NOT NULL DEFAULT 0,
                sub_buckets_json TEXT NOT NULL DEFAULT '[]'
             );
             CREATE INDEX IF NOT EXISTS idx_storage_repository_workspace_measured
                ON storage_repository_workspace_rollup(measured_at_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_repository_workspace_root (
                root_path TEXT PRIMARY KEY,
                filesystem_device INTEGER NOT NULL,
                filesystem_inode INTEGER NOT NULL,
                source TEXT NOT NULL,
                first_seen_millis INTEGER NOT NULL,
                last_seen_millis INTEGER NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_storage_repository_workspace_identity
                ON storage_repository_workspace_root(filesystem_device, filesystem_inode);
             CREATE TABLE IF NOT EXISTS storage_ownership_generation (
                generation_id INTEGER PRIMARY KEY AUTOINCREMENT,
                classifier_version INTEGER NOT NULL,
                measured_at_millis INTEGER NOT NULL,
                activated_at_millis INTEGER NOT NULL,
                status TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS storage_ownership_boundary_rollup (
                generation_id INTEGER NOT NULL,
                boundary_id TEXT NOT NULL,
                category_id TEXT NOT NULL,
                rule_id TEXT NOT NULL,
                rank INTEGER NOT NULL,
                root_path TEXT NOT NULL,
                filesystem_device INTEGER NOT NULL,
                filesystem_inode INTEGER NOT NULL,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                entry_count INTEGER NOT NULL,
                measured_at_millis INTEGER NOT NULL,
                duration_millis INTEGER NOT NULL,
                complete INTEGER NOT NULL,
                confidence TEXT NOT NULL,
                source TEXT NOT NULL,
                sub_buckets_json TEXT NOT NULL DEFAULT '[]',
                PRIMARY KEY (generation_id, boundary_id)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_ownership_rollup_category
                ON storage_ownership_boundary_rollup(generation_id, rank, category_id, root_path);
             CREATE TABLE IF NOT EXISTS storage_repository_artifact (
                generation_id INTEGER NOT NULL,
                boundary_id TEXT NOT NULL,
                artifact_id TEXT NOT NULL,
                path TEXT NOT NULL,
                relative_path TEXT NOT NULL,
                repository_root TEXT NOT NULL,
                repository_family_id TEXT NOT NULL,
                repository_family_root TEXT NOT NULL,
                repository_family_label TEXT NOT NULL,
                worktree INTEGER NOT NULL,
                kind TEXT NOT NULL,
                label TEXT NOT NULL,
                physical_bytes INTEGER NOT NULL,
                file_count INTEGER NOT NULL,
                newest_modified_millis INTEGER,
                newest_accessed_millis INTEGER,
                identity_device INTEGER,
                identity_inode INTEGER,
                identity_size_bytes INTEGER,
                identity_modified_millis INTEGER,
                identity_changed_millis INTEGER,
                identity_is_directory INTEGER,
                evidence_json TEXT NOT NULL DEFAULT '[]',
                confidence TEXT NOT NULL,
                git_ignored INTEGER NOT NULL,
                git_tracked INTEGER NOT NULL,
                cleanup_tier TEXT NOT NULL,
                cleanup_allowed INTEGER NOT NULL,
                cleanup_blockers_json TEXT NOT NULL DEFAULT '[]',
                default_cleanup_action TEXT NOT NULL,
                rebuild_instruction TEXT NOT NULL,
                estimated_rebuild_cost TEXT NOT NULL,
                PRIMARY KEY (generation_id, artifact_id)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_repository_artifact_family
                ON storage_repository_artifact(
                    generation_id, repository_family_id, physical_bytes DESC
                );
             CREATE INDEX IF NOT EXISTS idx_storage_repository_artifact_path
                ON storage_repository_artifact(path);
             CREATE TABLE IF NOT EXISTS storage_ownership_state (
                singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
                active_generation_id INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS storage_domain (
                domain_id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                source_root TEXT NOT NULL,
                domain_kind TEXT NOT NULL,
                path_prefix TEXT NOT NULL,
                item_count INTEGER NOT NULL,
                directory_count INTEGER NOT NULL,
                file_count INTEGER NOT NULL,
                logical_bytes INTEGER NOT NULL,
                physical_bytes INTEGER NOT NULL,
                safely_reclaimable_now_bytes INTEGER NOT NULL,
                maybe_reclaimable_bytes INTEGER NOT NULL,
                review_required_bytes INTEGER NOT NULL,
                dangerous_user_data_bytes INTEGER NOT NULL,
                last_measured_millis INTEGER NOT NULL,
                confidence TEXT NOT NULL DEFAULT 'indexed',
                source TEXT NOT NULL DEFAULT 'storage_file_index'
             );
             CREATE INDEX IF NOT EXISTS idx_storage_domain_source
                ON storage_domain(source_root);
             CREATE INDEX IF NOT EXISTS idx_storage_domain_kind
                ON storage_domain(domain_kind, physical_bytes DESC);
             CREATE TABLE IF NOT EXISTS storage_measurement_job (
                job_id TEXT PRIMARY KEY,
                job_kind TEXT NOT NULL,
                status TEXT NOT NULL,
                source TEXT NOT NULL,
                root_key TEXT NOT NULL,
                roots_json TEXT NOT NULL,
                dirty_paths_json TEXT NOT NULL DEFAULT '[]',
                started_at_millis INTEGER NOT NULL,
                updated_at_millis INTEGER NOT NULL,
                completed_at_millis INTEGER,
                measured_path_count INTEGER NOT NULL,
                measured_directory_count INTEGER NOT NULL,
                measured_file_count INTEGER NOT NULL,
                measured_bytes INTEGER NOT NULL,
                partial INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                next_attempt_millis INTEGER NOT NULL DEFAULT 0,
                lease_until_millis INTEGER,
                attempt_count INTEGER NOT NULL DEFAULT 0
             );
             CREATE INDEX IF NOT EXISTS idx_storage_measurement_job_root
                ON storage_measurement_job(root_key, updated_at_millis DESC);",
        )
    }

    pub(super) fn backfill_materialized_storage_index(
        connection: &Connection,
    ) -> rusqlite::Result<()> {
        let generation = materialized_storage_index_generation(connection)?;
        let current_generation = connection
            .query_row(
                "SELECT value FROM storage_index_meta
                 WHERE key = 'materialized_storage_index_generation'",
                [],
                |row| row.get::<_, String>(0),
            )
            .ok();
        let legacy_path_count = table_count(connection, "storage_file_index");
        let materialized_path_count = table_count(connection, "storage_path");
        if current_generation.as_deref() == Some(generation.as_str())
            && materialized_path_count == legacy_path_count
        {
            return Ok(());
        }
        if legacy_path_count > STORAGE_MATERIALIZED_SYNC_BACKFILL_MAX_ROWS {
            let deferred_generation = connection
                .query_row(
                    "SELECT value FROM storage_index_meta
                     WHERE key = 'materialized_storage_index_deferred_generation'",
                    [],
                    |row| row.get::<_, String>(0),
                )
                .ok();
            if deferred_generation.as_deref() != Some(generation.as_str()) {
                record_deferred_materialized_storage_backfill(
                    connection,
                    &generation,
                    legacy_path_count,
                )?;
            }
            return Ok(());
        }

        let mut statement =
            connection.prepare("SELECT DISTINCT source_root FROM storage_file_index")?;
        let rows = statement.query_map([], |row| row.get::<_, String>(0))?;
        let source_roots = rows.collect::<rusqlite::Result<BTreeSet<_>>>()?;
        refresh_materialized_storage_index_for_roots(connection, &source_roots)?;
        set_materialized_storage_index_generation(connection, &generation)?;
        connection.execute(
            "DELETE FROM storage_index_meta
             WHERE key = 'materialized_storage_index_deferred_generation'",
            [],
        )?;
        Ok(())
    }

    /// Run `ANALYZE` once for databases that have never collected planner
    /// statistics. Ongoing staleness is handled by `PRAGMA optimize` when the
    /// index handle drops.
    pub(super) fn ensure_query_planner_statistics(connection: &Connection) -> rusqlite::Result<()> {
        let has_statistics: i64 = connection.query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_stat1'",
            [],
            |row| row.get(0),
        )?;
        if has_statistics == 0 {
            connection.execute_batch("ANALYZE;")?;
        }
        Ok(())
    }

    /// Additive migration (no `schema_version` bump, mirroring
    /// `ensure_repository_inventory_cache_columns`): records the cleanup tier
    /// a row had before its latest upsert so tier transitions can be surfaced,
    /// and the composite recommendation score computed at flush time. Rows
    /// written before the migration keep the 0 default until their next scan
    /// refreshes them.
    fn ensure_storage_file_index_columns(connection: &Connection) -> rusqlite::Result<()> {
        for (column, ddl) in [
            (
                "previous_cleanup_tier",
                "ALTER TABLE storage_file_index
                 ADD COLUMN previous_cleanup_tier TEXT NOT NULL DEFAULT ''",
            ),
            (
                "recommendation_score",
                "ALTER TABLE storage_file_index
                 ADD COLUMN recommendation_score REAL NOT NULL DEFAULT 0",
            ),
        ] {
            let exists: i64 = connection.query_row(
                "SELECT COUNT(*)
                 FROM pragma_table_info('storage_file_index')
                 WHERE name = ?1",
                params![column],
                |row| row.get(0),
            )?;
            if exists == 0 {
                tolerate_duplicate_column(connection.execute(ddl, []))?;
            }
        }
        Ok(())
    }

    /// Additive DDL only: partial indexes that back `load_item_rows_page` sort
    /// keys. These deliberately avoid a `schema_version` bump because the
    /// version-mismatch path drops the user's scan history tables.
    fn ensure_storage_file_index_page_indexes(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_size
                ON storage_file_index(physical_bytes DESC, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_modified
                ON storage_file_index(modified_millis DESC, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_accessed
                ON storage_file_index(accessed_millis DESC, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_tier
                ON storage_file_index(cleanup_tier, safety, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_kind
                ON storage_file_index(kind, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_score
                ON storage_file_index(recommendation_score DESC, path)
                WHERE cleanup_tier <> '';
             CREATE INDEX IF NOT EXISTS idx_storage_file_index_page_large_dir
                ON storage_file_index(physical_bytes DESC, path)
                WHERE kind = 'large-directory';",
        )
    }

    /// Scan generations are additive schema.  The stage tables deliberately
    /// mirror the two legacy index tables so a running scan can be written in
    /// bounded transactions without exposing an incomplete view to readers.
    fn ensure_storage_scan_generation_schema(connection: &Connection) -> rusqlite::Result<()> {
        connection.execute_batch(concat!(
            "CREATE TABLE IF NOT EXISTS storage_scan_generation (
                generation_id INTEGER PRIMARY KEY AUTOINCREMENT,
                root_key TEXT NOT NULL,
                roots_json TEXT NOT NULL,
                mode TEXT NOT NULL,
                status TEXT NOT NULL,
                started_at_millis INTEGER NOT NULL,
                updated_at_millis INTEGER NOT NULL,
                completed_at_millis INTEGER,
                partial INTEGER NOT NULL DEFAULT 0,
                published INTEGER NOT NULL DEFAULT 0,
                error_message TEXT
             );
             CREATE INDEX IF NOT EXISTS idx_storage_scan_generation_root
                ON storage_scan_generation(root_key, published, updated_at_millis DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_scan_generation_status
                ON storage_scan_generation(status, updated_at_millis DESC);
             CREATE TABLE IF NOT EXISTS storage_scan_generation_stage_size (
                generation_id INTEGER NOT NULL,
                path TEXT NOT NULL,
                device INTEGER NOT NULL,
                inode INTEGER NOT NULL,
                modified_millis INTEGER NOT NULL,
                changed_millis INTEGER NOT NULL,
                kind TEXT NOT NULL,
                repo_root TEXT,
                size_bytes INTEGER NOT NULL,
                allocated_bytes INTEGER NOT NULL,
                entries INTEGER NOT NULL,
                truncated INTEGER NOT NULL,
                last_scan_millis INTEGER NOT NULL,
                PRIMARY KEY (generation_id, path)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_scan_generation_stage_size_path
                ON storage_scan_generation_stage_size(generation_id, path);
             CREATE TABLE IF NOT EXISTS storage_scan_generation_stage_file (
                generation_id INTEGER NOT NULL,
                path TEXT NOT NULL,
",
            indexed_file_columns!(),
            ",
                previous_cleanup_tier TEXT NOT NULL DEFAULT '',
                recommendation_score REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (generation_id, path)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_scan_generation_stage_file_root
                ON storage_scan_generation_stage_file(generation_id, source_root, physical_bytes DESC);
             CREATE TABLE IF NOT EXISTS storage_scan_generation_stage_fingerprint (
                generation_id INTEGER NOT NULL,
                path TEXT NOT NULL,
                fingerprint BLOB NOT NULL,
                source TEXT NOT NULL,
                measured_at_millis INTEGER NOT NULL,
                PRIMARY KEY (generation_id, path)
             );
             CREATE INDEX IF NOT EXISTS idx_storage_scan_generation_stage_fingerprint_path
                ON storage_scan_generation_stage_fingerprint(generation_id, path);"))
    }

    fn ensure_storage_measurement_job_columns(connection: &Connection) -> rusqlite::Result<()> {
        for (column, ddl) in [
            (
                "next_attempt_millis",
                "ALTER TABLE storage_measurement_job
                 ADD COLUMN next_attempt_millis INTEGER NOT NULL DEFAULT 0",
            ),
            (
                "lease_until_millis",
                "ALTER TABLE storage_measurement_job
                 ADD COLUMN lease_until_millis INTEGER",
            ),
            (
                "attempt_count",
                "ALTER TABLE storage_measurement_job
                 ADD COLUMN attempt_count INTEGER NOT NULL DEFAULT 0",
            ),
        ] {
            let exists: i64 = connection.query_row(
                "SELECT COUNT(*)
                 FROM pragma_table_info('storage_measurement_job')
                 WHERE name = ?1",
                params![column],
                |row| row.get(0),
            )?;
            if exists == 0 {
                tolerate_duplicate_column(connection.execute(ddl, []))?;
            }
        }
        connection.execute_batch(
            "CREATE INDEX IF NOT EXISTS idx_storage_measurement_job_status
                ON storage_measurement_job(status, next_attempt_millis, updated_at_millis DESC);
             CREATE INDEX IF NOT EXISTS idx_storage_measurement_job_lease
                ON storage_measurement_job(status, lease_until_millis);",
        )?;
        Ok(())
    }

    fn ensure_storage_dirty_path_columns(connection: &Connection) -> rusqlite::Result<()> {
        let exists: i64 = connection.query_row(
            "SELECT COUNT(*)
             FROM pragma_table_info('storage_dirty_path')
             WHERE name = 'last_event_id'",
            [],
            |row| row.get(0),
        )?;
        if exists == 0 {
            tolerate_duplicate_column(connection.execute(
                "ALTER TABLE storage_dirty_path
                 ADD COLUMN last_event_id INTEGER",
                [],
            ))?;
        }
        let deferred_exists: i64 = connection.query_row(
            "SELECT COUNT(*)
             FROM pragma_table_info('storage_dirty_path')
             WHERE name = 'deferred_at_millis'",
            [],
            |row| row.get(0),
        )?;
        if deferred_exists == 0 {
            tolerate_duplicate_column(connection.execute(
                "ALTER TABLE storage_dirty_path
                 ADD COLUMN deferred_at_millis INTEGER",
                [],
            ))?;
        }
        Ok(())
    }

    fn ensure_repository_inventory_cache_columns(connection: &Connection) -> rusqlite::Result<()> {
        let exists: i64 = connection.query_row(
            "SELECT COUNT(*)
             FROM pragma_table_info('storage_repository_inventory_cache')
             WHERE name = 'repository_fingerprint'",
            [],
            |row| row.get(0),
        )?;
        if exists == 0 {
            tolerate_duplicate_column(connection.execute(
                "ALTER TABLE storage_repository_inventory_cache
                 ADD COLUMN repository_fingerprint TEXT NOT NULL DEFAULT ''",
                [],
            ))?;
        }
        Ok(())
    }

    /// Persist the best-effort newest access time separately from modification
    /// time. Derived age bands stay out of SQLite so they continue aging on
    /// every cache-first projection without requiring another filesystem walk.
    fn ensure_repository_artifact_columns(connection: &Connection) -> rusqlite::Result<()> {
        for (column, ddl) in [
            (
                "newest_accessed_millis",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN newest_accessed_millis INTEGER",
            ),
            (
                "identity_device",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_device INTEGER",
            ),
            (
                "identity_inode",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_inode INTEGER",
            ),
            (
                "identity_size_bytes",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_size_bytes INTEGER",
            ),
            (
                "identity_modified_millis",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_modified_millis INTEGER",
            ),
            (
                "identity_changed_millis",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_changed_millis INTEGER",
            ),
            (
                "identity_is_directory",
                "ALTER TABLE storage_repository_artifact
                 ADD COLUMN identity_is_directory INTEGER",
            ),
        ] {
            let exists: i64 = connection.query_row(
                "SELECT COUNT(*)
                 FROM pragma_table_info('storage_repository_artifact')
                 WHERE name = ?1",
                params![column],
                |row| row.get(0),
            )?;
            if exists == 0 {
                tolerate_duplicate_column(connection.execute(ddl, []))?;
            }
        }
        Ok(())
    }
}
