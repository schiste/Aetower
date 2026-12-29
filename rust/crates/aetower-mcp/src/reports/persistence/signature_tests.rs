use super::*;
use std::cell::Cell;

fn fixture() -> std::io::Result<PersistenceItem> {
    let mut item = parse_cron_lines("0 1 * * * example", 0).remove(0);
    item.kind = "launch-agent".to_owned();
    item.program = Some(std::env::current_exe()?.display().to_string());
    Ok(item)
}

fn result(classification: &str) -> ProcessSignatureInfo {
    ProcessSignatureInfo {
        signed: classification == "developer_id",
        classification: classification.to_owned(),
        signing_id: None,
        team_id: None,
        authority: Vec::new(),
        notarized: None,
        is_adhoc: false,
        note: None,
    }
}

#[test]
fn reuse_a_probe_without_freezing_the_age_based_risk_or_label() -> std::io::Result<()> {
    let cache = FileCache::default();
    let source = FileMetadataSnapshot {
        exists: true,
        modified_at_millis: Some(0),
        size_bytes: Some(12),
    };
    let mut recent = [fixture()?];
    recent[0].recently_modified = recently_modified(RECENT_CHANGE_WINDOW_MILLIS, &source, None);
    let mut older = recent.clone();
    older[0].recently_modified = recently_modified(RECENT_CHANGE_WINDOW_MILLIS + 1, &source, None);
    older[0].label = Some("new label".into());
    older[0].run_at_load = Some(true);
    // Keep the externally visible fingerprint unchanged. It cannot certify freshness.
    assert_eq!(cache_key_for(&recent, &[]), cache_key_for(&older, &[]));
    sign_items(&mut recent, &cache, |_| result("developer_id"));
    sign_items(&mut older, &cache, |_| panic!("duplicate probe"));
    assert_eq!(recent[0].risk_level, "review");
    assert_eq!(older[0].risk_level, "expected");
    assert_eq!(older[0].label.as_deref(), Some("new label"));
    assert_eq!(older[0].run_at_load, Some(true));
    assert_eq!(summarize_items(&older).recently_modified_count, 0);
    Ok(())
}

#[test]
fn retry_transient_signing_outcomes_only_on_the_next_scan() -> std::io::Result<()> {
    let cache = FileCache::default();
    let calls = Cell::new(0);
    let mut rows = vec![fixture()?; 10];
    sign_items(&mut rows, &cache, |_| {
        calls.set(calls.get() + 1);
        result("unknown")
    });
    assert_eq!(calls.get(), 1);
    let mut next = [fixture()?];
    sign_items(&mut next, &cache, |_| result("unsigned"));
    assert_eq!(next[0].risk_level, "danger");
    Ok(())
}
