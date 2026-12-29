use super::{Connection, StorageSizeIndex, tolerate_duplicate_column};

/// The order in which changes reach SQLite is independent of the event clock.
/// A missing counter must never authorize cleanup.
#[derive(Clone, Copy)]
pub(in super::super) struct DirtyRevision(pub(super) i64);

impl StorageSizeIndex {
    pub(in super::super) fn dirty_revision(&self) -> DirtyRevision {
        let Some(connection) = self.connection.as_ref() else {
            return DirtyRevision(-1);
        };
        match connection.query_row(
            "SELECT value FROM storage_index_meta WHERE key = 'dirty_revision'",
            [],
            |row| row.get::<_, i64>(0),
        ) {
            Ok(value) => DirtyRevision(value),
            Err(error) => {
                self.record_queue_error("read_dirty_revision", &error);
                DirtyRevision(-1)
            }
        }
    }
}

pub(super) fn install(connection: &Connection) -> rusqlite::Result<()> {
    // All identifiers are fixed here. Local triggers also cover older clients
    // writing the same index and roll back together with a failed event batch.
    connection.execute(
        "INSERT OR IGNORE INTO storage_index_meta(key, value) VALUES ('dirty_revision', 0)",
        [],
    )?;
    for (table, key, pending, fields) in [
        (
            "storage_dirty_path",
            "path",
            "NEW.status = 'dirty'",
            "event_count, status, last_event_id, last_seen_millis",
        ),
        (
            "storage_unknown_gap",
            "root_path",
            "NEW.unresolved <> 0",
            "unresolved, last_event_id, last_seen_millis",
        ),
    ] {
        if !connection.column_exists(None, table, "change_revision")? {
            tolerate_duplicate_column(connection.execute(
                &format!(
                    "ALTER TABLE {table} ADD COLUMN change_revision INTEGER NOT NULL DEFAULT 0"
                ),
                [],
            ))?;
        }
        // The trigger's own revision-only update cannot trigger another bump.
        for (suffix, event) in [
            ("insert", "INSERT".to_owned()),
            ("update", format!("UPDATE OF {fields}")),
        ] {
            connection.execute_batch(&format!(
                "CREATE TRIGGER IF NOT EXISTS {table}_revision_{suffix}
                 AFTER {event} ON {table} WHEN {pending}
                 BEGIN
                    UPDATE storage_index_meta SET value = value + 1
                     WHERE key = 'dirty_revision' AND value < 9223372036854775807;
                    SELECT CASE WHEN changes() <> 1 THEN RAISE(ABORT, 'dirty revision unavailable') END;
                    UPDATE {table}
                       SET change_revision = (SELECT value FROM storage_index_meta WHERE key = 'dirty_revision')
                     WHERE {key} = NEW.{key};
                 END;"
            ))?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::params;

    #[test]
    fn dirty_revision_migrates_existing_rows_and_rolls_back() -> rusqlite::Result<()> {
        let connection = Connection::open_in_memory()?;
        connection.execute_batch(
            "CREATE TABLE storage_index_meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
             CREATE TABLE storage_dirty_path(path TEXT PRIMARY KEY, status TEXT, event_count INTEGER);
             CREATE TABLE storage_unknown_gap(root_path TEXT PRIMARY KEY, unresolved INTEGER);
             INSERT INTO storage_dirty_path VALUES ('old', 'dirty', 1);
             INSERT INTO storage_unknown_gap VALUES ('old', 1);",
        )?;
        install(&connection)?;
        let read = || {
            connection.query_row(
                "SELECT change_revision, event_count FROM storage_dirty_path WHERE path = 'old'",
                [],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
            )
        };
        assert_eq!(read()?, (0, 1));
        connection
            .execute_batch("BEGIN; UPDATE storage_dirty_path SET event_count = 2; ROLLBACK;")?;
        assert_eq!(read()?, (0, 1));
        connection.execute("UPDATE storage_dirty_path SET event_count = 3", [])?;
        install(&connection)?;
        assert_eq!(read()?, (1, 3));
        Ok(())
    }

    #[test]
    fn dirty_revision_protects_late_children_changes_and_gaps() -> Result<(), String> {
        let root = std::env::temp_dir().join(format!("aetower-revisions-{}", std::process::id()));
        std::fs::create_dir(&root).map_err(|error| error.to_string())?;
        let index = StorageSizeIndex::open_in_directory_for_test(&root);
        let path = index.path.as_ref().ok_or_else(|| index.status.clone())?;
        let writer = Connection::open(path).map_err(|error| error.to_string())?;
        let change = |path: &str, time: i64| {
            writer
                .execute(
                    "INSERT INTO storage_dirty_path(path, source, first_seen_millis, last_seen_millis)
                     VALUES (?1, 'test', ?2, ?2)
                     ON CONFLICT(path) DO UPDATE SET last_seen_millis = excluded.last_seen_millis,
                         event_count = event_count + 1",
                    params![path, time],
                )
                .map_err(|error| error.to_string())
        };
        let gap = || {
            writer
                .execute(
                    "INSERT INTO storage_unknown_gap (root_path, source, reason, first_seen_millis, last_seen_millis)
                     VALUES ('/wörk', 'test', 'replay', 10, 10)
                     ON CONFLICT(root_path) DO UPDATE SET unresolved = 1",
                    [],
                )
                .map_err(|error| error.to_string())
        };
        change("/wörk/current", 10)?;
        change("/wörk/old", 10)?;
        gap()?;
        let cutoff = index.dirty_revision();
        change("/wörk/current", 10)?;
        change("/wörk/new", 5)?;
        gap()?;
        index.mark_dirty_paths_deferred_checked(&["/wörk/current".into()], 15, cutoff)?;
        index.mark_dirty_paths_clean_checked(&["/wörk".into()], 20, cutoff)?;
        let pending = || {
            writer.query_row(
                "SELECT COUNT(*) FROM storage_dirty_path WHERE status = 'dirty' AND deferred_at_millis IS NULL",
                [],
                |row| row.get::<_, i64>(0),
            ).map_err(|error| error.to_string())
        };
        let unresolved = || {
            writer
                .query_row(
                    "SELECT unresolved FROM storage_unknown_gap WHERE root_path = '/wörk'",
                    [],
                    |row| row.get::<_, bool>(0),
                )
                .map_err(|error| error.to_string())
        };
        assert_eq!(pending()?, 2);
        assert!(unresolved()?);
        index.mark_dirty_paths_clean_checked(&["/wörk".into()], 30, index.dirty_revision())?;
        assert_eq!(pending()?, 0);
        assert!(!unresolved()?);
        drop(writer);
        drop(index);
        std::fs::remove_dir_all(root).map_err(|error| error.to_string())
    }
}
