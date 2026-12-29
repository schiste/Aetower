use super::*;

fn populated() -> HistoryStore {
    let store = HistoryStore::open(&temp_db(), 1).unwrap();
    store.writer.store(material_snapshot(1, 100)).unwrap();
    store.writer.flush().unwrap();
    store.conn.execute_batch(
        "INSERT INTO snapshot_quarantine (captured_at_millis, sequence, quarantined_at_millis, reason)
         VALUES (100, 1, 150, 'test');",
    ).unwrap();
    store
}

fn counts(store: &HistoryStore) -> (i64, i64, i64) {
    store
        .conn
        .query_row(
            "SELECT (SELECT COUNT(*) FROM snapshots),
                (SELECT COUNT(*) FROM snapshot_quarantine),
                (SELECT COUNT(*) FROM history_rollups)",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap()
}

#[test]
fn prune_rolls_back_both_deletes_and_preserves_older_rollup_window() {
    let store = populated();
    let before = counts(&store);
    assert!(before.2 > 0);
    store
        .conn
        .execute_batch(
            "CREATE TRIGGER reject_prune BEFORE DELETE ON snapshot_quarantine
         BEGIN SELECT RAISE(ABORT, 'reject prune'); END;",
        )
        .unwrap();
    assert_eq!(store.prune(100).unwrap(), 0);
    assert!(
        store
            .prune(101)
            .unwrap_err()
            .starts_with("prune: reject prune")
    );
    assert_eq!(counts(&store), before);
    store
        .conn
        .execute_batch("DROP TRIGGER reject_prune")
        .unwrap();
    assert_eq!(store.prune(101).unwrap(), 2);
    assert_eq!(counts(&store), (0, 0, before.2));
}

#[test]
fn clear_rolls_back_when_the_final_delete_fails() {
    let store = populated();
    let before = counts(&store);
    store
        .conn
        .execute_batch(
            "CREATE TRIGGER reject_clear BEFORE DELETE ON history_rollups
         BEGIN SELECT RAISE(ABORT, 'reject clear'); END;",
        )
        .unwrap();
    assert!(
        store
            .clear_all()
            .unwrap_err()
            .starts_with("clear rollups: reject clear")
    );
    assert_eq!(counts(&store), before);
    store
        .conn
        .execute_batch("DROP TRIGGER reject_clear")
        .unwrap();
    store.clear_all().unwrap();
    assert_eq!(counts(&store), (0, 0, 0));
}

#[test]
fn oversized_limits_cannot_become_negative_offsets() {
    let store = populated();
    let before = counts(&store);
    assert_eq!(store.writer.prune_keep_latest(i64::MAX as u64).unwrap(), 0);
    assert!(store.writer.prune_keep_latest(u64::MAX).is_err());
    assert!(store.writer.trim_quarantine_keep_latest(u64::MAX).is_err());
    assert!(store.prune(u64::MAX).is_err());
    assert!(store.prune_rollups(u64::MAX).is_err());
    assert_eq!(counts(&store), before);
}

#[test]
fn clear_preserves_accounting_for_subsequent_queued_writes() {
    let store = populated();
    // Prevent the writer from finishing Clear before the next Store is queued.
    store.conn.execute_batch("BEGIN IMMEDIATE").unwrap();
    let (reply, result) = mpsc::channel();
    store
        .writer
        .command_tx
        .send(HistoryCommand::Mutate(Mutation::Clear, reply))
        .unwrap();
    store.writer.store(material_snapshot(2, 200)).unwrap();
    store.conn.execute_batch("COMMIT").unwrap();
    result
        .recv_timeout(Duration::from_secs(5))
        .unwrap()
        .unwrap();
    store.writer.flush().unwrap();
    assert_eq!(store.writer.pending_writes(), 0);
    assert_eq!(counts(&store).0, 1);
}

#[test]
fn channel_retains_the_original_failure_until_the_boundary() {
    use std::error::Error;
    let store = populated();
    store
        .conn
        .execute_batch("DROP TABLE snapshot_quarantine")
        .unwrap();
    let (reply, result) = mpsc::channel();
    store
        .writer
        .command_tx
        .send(HistoryCommand::Mutate(Mutation::Prune(101), reply))
        .unwrap();
    let failure = result
        .recv_timeout(Duration::from_secs(5))
        .unwrap()
        .unwrap_err();
    assert!(matches!(failure, MutationError::Sql("prune", _)));
    assert!(failure.source().unwrap().is::<rusqlite::Error>());
    let mut conn = Connection::open_in_memory().unwrap();
    let limit = Mutation::KeepQuarantine(u64::MAX)
        .execute(&mut conn)
        .unwrap_err();
    assert!(matches!(limit, MutationError::OutOfRange(_)));
    assert!(limit.source().unwrap().is::<std::num::TryFromIntError>());
}

#[test]
fn disconnected_queue_does_not_report_an_sqlite_failure() {
    let mut store = populated();
    store.writer.shutdown();
    let failure = store.writer.clear_all().unwrap_err();
    assert!(matches!(failure, MutationError::Queue(_)));
    assert!(failure.to_string().starts_with("history writer queue: "));
}

#[test]
fn zero_retention_keeps_one_and_breaks_equal_times_by_newest_id() {
    let store = populated();
    store.writer.store(material_snapshot(2, 100)).unwrap();
    assert_eq!(store.writer.prune_keep_latest(0).unwrap(), 1);
    let remaining: i64 = store
        .conn
        .query_row("SELECT sequence FROM snapshots", [], |row| row.get(0))
        .unwrap();
    assert_eq!(remaining, 2);
}
