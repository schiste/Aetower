use super::*;

fn schema(connection: &Connection) -> rusqlite::Result<Vec<(String, String)>> {
    connection
        .prepare("SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name LIKE '%storage%' ORDER BY name")?
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect()
}

#[test]
fn legacy_and_fresh_storage_install_the_same_schema() -> rusqlite::Result<()> {
    let fresh = Connection::open_in_memory()?;
    StorageSizeIndex::prepare_schema(&fresh)?;
    let legacy = Connection::open_in_memory()?;
    legacy.execute_batch(
        "CREATE TABLE storage_index_meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
         INSERT INTO storage_index_meta VALUES ('schema_version', 1);
         CREATE TABLE storage_size_index(obsolete TEXT);
         CREATE TABLE local_notes(note TEXT);
         INSERT INTO local_notes VALUES ('retain');",
    )?;
    StorageSizeIndex::prepare_schema(&legacy)?;
    // The preexisting metadata table has different SQL whitespace.
    let without_meta = |connection: &Connection| -> rusqlite::Result<Vec<_>> {
        let mut objects = schema(connection)?;
        objects.retain(|(name, _)| name != "storage_index_meta");
        Ok(objects)
    };
    assert_eq!(without_meta(&legacy)?, without_meta(&fresh)?);
    legacy.execute(
        "INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
         VALUES ('preserved', 'test', 1, 1)",
        [],
    )?;
    StorageSizeIndex::prepare_schema(&legacy)?;
    let retained: (i64, String, String) = legacy.query_row(
        "SELECT value, path, note FROM storage_index_meta, storage_dirty_path, local_notes
         WHERE key = 'schema_version'",
        [],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?;
    assert_eq!(
        retained,
        (
            STORAGE_INDEX_SCHEMA_VERSION,
            "preserved".into(),
            "retain".into()
        )
    );
    Ok(())
}

#[test]
fn broken_storage_migration_restores_prior_generation() -> rusqlite::Result<()> {
    let connection = Connection::open_in_memory()?;
    connection.execute_batch(
        "CREATE TABLE storage_index_meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
         INSERT INTO storage_index_meta VALUES ('schema_version', 1);
         CREATE TABLE storage_size_index(obsolete TEXT);
         INSERT INTO storage_size_index VALUES ('saved');
         CREATE TABLE storage_dirty_path(incompatible_column TEXT);",
    )?;
    assert!(StorageSizeIndex::prepare_schema(&connection).is_err());
    let retained: (i64, String) = connection.query_row(
        "SELECT value, obsolete FROM storage_index_meta, storage_size_index WHERE key = 'schema_version'",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    assert_eq!(retained, (1, "saved".into()));
    Ok(())
}

#[test]
fn legacy_measurement_jobs_get_retry_columns_before_indexes() -> rusqlite::Result<()> {
    let connection = Connection::open_in_memory()?;
    connection.execute_batch(
        "CREATE TABLE storage_measurement_job(
             job_id TEXT PRIMARY KEY, root_key TEXT, status TEXT, updated_at_millis INTEGER
         );
         INSERT INTO storage_measurement_job VALUES ('saved', 'root', 'queued', 10);",
    )?;
    for _ in 0..2 {
        StorageSizeIndex::prepare_schema(&connection)?;
        let saved: (i64, Option<i64>, i64) = connection.query_row(
            "SELECT next_attempt_millis, lease_until_millis, attempt_count
             FROM storage_measurement_job INDEXED BY idx_storage_measurement_job_status
             WHERE status='queued' AND job_id='saved'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )?;
        assert_eq!(saved, (0, None, 0));
        let queued: i64 = connection.query_row(
            "SELECT COUNT(*) FROM storage_measurement_job INDEXED BY idx_storage_measurement_job_lease
             WHERE status='queued' AND lease_until_millis IS NULL",
            [],
            |row| row.get(0),
        )?;
        assert_eq!(queued, 1);
    }
    Ok(())
}
