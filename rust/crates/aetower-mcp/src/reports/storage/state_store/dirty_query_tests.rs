use super::*;
use rusqlite::ffi;
use std::ffi::c_void;

fn fixture() -> rusqlite::Result<StorageSizeIndex> {
    let db = Connection::open_in_memory()?;
    StorageSizeIndex::prepare_schema(&db)?;
    Ok(StorageSizeIndex::with_status(Some(db), None, "test".into()))
}

#[test]
fn storage_dirty_queue_matches_longest_whole_domain_prefix() -> rusqlite::Result<()> {
    let index = fixture()?;
    let db = index
        .connection
        .as_ref()
        .ok_or(rusqlite::Error::InvalidQuery)?;
    db.execute_batch(
        "WITH rules(id, prefix, kind) AS (VALUES
            ('1', '/work/é', 'developer'),
            ('2', '/work/é/part', 'media'),
            ('3', '/work/é/part', 'container'),
            ('4', '/work/docs', 'downloads'))
         INSERT INTO storage_domain(domain_id, label, source_root, path_prefix, domain_kind,
            item_count, directory_count, file_count, logical_bytes, physical_bytes,
            safely_reclaimable_now_bytes, maybe_reclaimable_bytes, review_required_bytes,
            dangerous_user_data_bytes, last_measured_millis)
         SELECT id, id, '/work', prefix, kind, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 FROM rules;
         INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
         VALUES ('/work/é/part/file', 'test', 1, 1),
                ('/work/é/partial/file', 'test', 1, 1),
                ('/work/docs', 'test', 1, 1),
                ('/work/other', 'test', 1, 1);",
    )?;
    assert_eq!(
        index.load_dirty_path_strings(&[], 4),
        [
            "/work/é/partial/file",
            "/work/docs",
            "/work/é/part/file",
            "/work/other"
        ]
    );
    db.execute("DELETE FROM storage_domain", [])?;
    assert_eq!(index.load_dirty_path_strings(&[], 1), ["/work/docs"]);
    Ok(())
}

#[test]
fn storage_dirty_queue_limits_before_filtering_visible_roots() -> rusqlite::Result<()> {
    let index = fixture()?;
    let db = index
        .connection
        .as_ref()
        .ok_or(rusqlite::Error::InvalidQuery)?;
    db.execute_batch(
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 17)
         INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
         SELECT CASE WHEN i = 17 THEN '/work/last' ELSE '/other/item-' || i END, 'test', i, i FROM n;",
    )?;
    let roots = [PathBuf::from("/work")];
    assert!(index.load_dirty_path_strings(&roots, 1).is_empty());
    assert_eq!(index.load_dirty_path_strings(&roots, 2), ["/work/last"]);
    Ok(())
}

#[test]
fn storage_dirty_queue_statement_count_is_constant_cold_and_warm() -> rusqlite::Result<()> {
    thread_local! {
        static STATEMENTS: Cell<usize> = const { Cell::new(0) };
    }

    extern "C" fn count(_: u32, _: *mut c_void, _: *mut c_void, _: *mut c_void) -> i32 {
        STATEMENTS.set(STATEMENTS.get() + 1);
        0
    }

    let mut measurements = Vec::new();
    for rows in [1, STORAGE_DIRTY_QUEUE_CANDIDATE_CAP] {
        let index = fixture()?;
        let db = index
            .connection
            .as_ref()
            .ok_or(rusqlite::Error::InvalidQuery)?;
        db.execute(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < ?1)
             INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
             SELECT '/work/item-' || i, 'test', i, i FROM n",
            [rows as i64],
        )?;
        // SAFETY: this connection is private to the test. The synchronous
        // callback has no borrowed context and touches only a thread-local count.
        let result = unsafe {
            ffi::sqlite3_trace_v2(
                db.handle(),
                ffi::SQLITE_TRACE_STMT,
                Some(count),
                std::ptr::null_mut(),
            )
        };
        assert_eq!(result, ffi::SQLITE_OK);
        for _ in 0..2 {
            STATEMENTS.set(0);
            let records = index.load_dirty_path_records_with_policy(&[], 512, 10_000);
            measurements.push(STATEMENTS.get());
            assert_eq!(records.len(), rows.min(512));
        }
    }
    // Volatile-path compaction issues BEGIN, SELECT and COMMIT. Scoring
    // adds just the bounded candidate query and one domain projection.
    assert_eq!(measurements, [5, 5, 5, 5]);
    Ok(())
}

#[test]
fn storage_dirty_scalar_reads_respect_literal_roots_and_overlap() -> rusqlite::Result<()> {
    let index = fixture()?;
    let connection = index
        .connection
        .as_ref()
        .ok_or(rusqlite::Error::InvalidQuery)?;
    connection.execute_batch(
        "INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
         VALUES ('/work/%_é', 'test', 15, 20), ('/work/%_é/dir/a', 'test', 11, 24),
                ('/work/%_éz', 'test', 2, 60), ('/work/abé/b', 'test', 3, 70),
                ('/WORK/%_é/c', 'test', 1, 100);
         INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis, status)
         VALUES ('/other/clean', 'test', 0, 110, 'clean');",
    )?;
    let roots = [PathBuf::from("/work/%_é"), PathBuf::from("/work/%_é/dir")];
    let summary = index.dirty_path_summary(&roots, 1);
    assert_eq!(summary.dirty_path_count, 2);
    assert_eq!(summary.oldest_dirty_millis, Some(11));
    assert_eq!(summary.latest_dirty_millis, Some(24));
    assert_eq!(summary.sample_paths.len(), 1);
    let mut missing = vec![PathBuf::from("/other"); MAX_ROOTS + 1];
    assert!(!StorageSizeIndex::has_pending_measurements(
        connection, &missing
    )?);
    let empty = index.dirty_path_summary(&missing, 1);
    assert_eq!(
        (
            empty.dirty_path_count,
            empty.oldest_dirty_millis,
            empty.latest_dirty_millis
        ),
        (0, None, None)
    );
    missing.push(roots[0].clone());
    assert!(StorageSizeIndex::has_pending_measurements(
        connection, &missing
    )?);
    assert_eq!(index.dirty_path_summary(&missing, 1).dirty_path_count, 2);
    assert_eq!(index.dirty_path_summary(&[], 1).dirty_path_count, 5);
    Ok(())
}
