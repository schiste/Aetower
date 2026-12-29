use super::*;

#[test]
fn snapshot_cap_preserves_budget_precedence_and_equal_size_reason() {
    let mut policy = HistoryRetentionPolicy {
        target_snapshot_count: 160,
        soft_max_store_bytes: 200,
        max_wal_bytes: 10,
        ..test_retention_policy()
    };
    let mut report = HistoryMaintenanceReport {
        store_bytes_after: 400,
        ..HistoryMaintenanceReport::default()
    };
    assert_eq!(
        policy.snapshot_cap(300, &report),
        Some((160, "target-snapshot-cap"))
    );
    for target in [150, 500] {
        policy.target_snapshot_count = target;
        assert_eq!(
            policy.snapshot_cap(300, &report),
            Some((150, "size-pressure-snapshot-cap"))
        );
    }

    policy.target_snapshot_count = 100;
    report.store_bytes_after = 200;
    report.wal_bytes_after = 10;
    assert_eq!(policy.snapshot_cap(300, &report), None);
    report.wal_bytes_after += 1;
    assert_eq!(
        policy.snapshot_cap(300, &report),
        Some((100, "target-snapshot-cap"))
    );
}

#[test]
fn cancellation_at_snapshot_cap_preserves_rows_and_previous_maintenance() -> Result<(), String> {
    let path = temp_db();
    let mut store = HistoryStore::open(&path, 1)?;
    for sequence in 1..=6 {
        store.maybe_store(&material_snapshot(sequence, sequence * 1_000));
    }
    store.writer.flush()?;
    let hard_cap = HistoryRetentionPolicy {
        hard_max_snapshot_count: 4,
        ..test_retention_policy()
    };
    let target_cap = HistoryRetentionPolicy {
        soft_max_snapshot_count: 3,
        target_snapshot_count: 2,
        ..hard_cap
    };

    // Simulate cancellation after the earlier maintenance phase, bypassing
    // the initial cancellation check on the public entry point.
    let cancelled = Arc::new(AtomicBool::new(true));
    for policy in [target_cap, hard_cap] {
        let mut report = HistoryMaintenanceReport {
            checkpointed: true,
            pruned_rows: 1,
            aggressive_reason: Some("emergency-retention".to_owned()),
            ..HistoryMaintenanceReport::default()
        };
        store.apply_snapshot_cap(&policy, &mut report, Some(&cancelled))?;
        assert!(report.cancelled && report.checkpointed);
        assert_eq!(report.pruned_rows, 1);
        assert_eq!(
            report.aggressive_reason.as_deref(),
            Some("emergency-retention")
        );
        assert_eq!(store.load_range(0, 10_000)?.len(), 6);
    }

    let hard = store.maintain_with_policy(hard_cap)?;
    assert_eq!(hard.pruned_rows, 2);
    assert_eq!(hard.aggressive_reason.as_deref(), Some("snapshot-hard-cap"));
    let target = store.maintain_with_policy(target_cap)?;
    assert_eq!(target.pruned_rows, 2);
    assert_eq!(
        target.aggressive_reason.as_deref(),
        Some("snapshot-count,target-snapshot-cap")
    );
    let kept: Vec<_> = store
        .load_range(0, 10_000)?
        .into_iter()
        .map(|s| s.sequence)
        .collect();
    assert_eq!(kept, [5, 6]);
    drop(store);
    fs::remove_file(path).map_err(|error| error.to_string())
}
