use aetower_diagnostics::{
    DiagnosticsEvent, DiagnosticsLevel, DiagnosticsQuery, DiagnosticsStore, DiagnosticsSubsystem,
};

fn emit(store: &DiagnosticsStore, level: DiagnosticsLevel, timestamp: u64, message: &str) {
    store.emit(
        DiagnosticsEvent::builder(level, DiagnosticsSubsystem::Engine, "probe", message)
            .timestamp_millis(timestamp)
            .build(),
    );
}

fn messages(store: &DiagnosticsStore, query: &DiagnosticsQuery) -> Vec<String> {
    store
        .query(query)
        .into_iter()
        .map(|event| event.message)
        .collect()
}

#[test]
fn a_large_limit_only_reads_the_available_records() -> std::io::Result<()> {
    let path = std::env::temp_dir().join(format!("diag-empty-{}.ndjson", std::process::id()));
    let store = DiagnosticsStore::with_persistence(2, &path, 8)?;
    let query = DiagnosticsQuery {
        limit: usize::MAX,
        include_persisted: true,
        ..Default::default()
    };
    assert!(store.query(&query).is_empty());
    emit(&store, DiagnosticsLevel::Warn, 10, "log and ring");
    emit(&store, DiagnosticsLevel::Debug, 20, "ring only");
    assert_eq!(messages(&store, &query), ["ring only", "log and ring"]);
    drop(store);
    std::fs::remove_file(path)
}

#[test]
fn merge_preserves_tail_filter_order_and_ties() -> std::io::Result<()> {
    let path = std::env::temp_dir().join(format!("diag-merge-{}.ndjson", std::process::id()));
    let store = DiagnosticsStore::with_persistence(3, &path, 16)?;
    for (time, label) in [
        (90, "outside"),
        (30, "older"),
        (10, "early"),
        (20, "late"),
        (40, "both"),
    ] {
        emit(&store, DiagnosticsLevel::Warn, time, label);
    }
    emit(&store, DiagnosticsLevel::Debug, 40, "ring tie");
    emit(&store, DiagnosticsLevel::Debug, 15, "ring last");

    let mut query = DiagnosticsQuery {
        limit: 10,
        ..Default::default()
    };
    assert_eq!(messages(&store, &query), ["both", "ring tie", "ring last"]);
    query.include_persisted = true;
    assert_eq!(
        messages(&store, &query),
        [
            "outside",
            "both",
            "ring tie",
            "older",
            "late",
            "ring last",
            "early"
        ]
    );
    query.limit = 1;
    assert_eq!(messages(&store, &query), ["both"]);
    query.search = Some("  OUTSIDE ".into());
    assert!(
        store.query(&query).is_empty(),
        "apply four-record tail before search"
    );
    query.limit = 2;
    assert_eq!(messages(&store, &query), ["outside"]);
    query.minimum_level = Some(DiagnosticsLevel::Warn);
    query.since_millis = Some(30);
    query.search = None;
    assert_eq!(messages(&store, &query), ["outside", "both"]);
    drop(store);
    std::fs::remove_file(path)
}
