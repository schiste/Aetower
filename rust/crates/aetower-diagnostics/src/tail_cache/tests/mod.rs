use super::*;
use crate::{DiagnosticsLevel, DiagnosticsQuery, DiagnosticsStore, DiagnosticsSubsystem};
use parking_lot::{MappedMutexGuard, MutexGuard};
use std::{io, sync::Barrier, thread};

fn with_log(
    name: &str,
    test: impl FnOnce(&DiagnosticsStore, &Path) -> io::Result<()>,
) -> io::Result<()> {
    let path = std::env::temp_dir().join(format!("tail-{name}-{}.ndjson", std::process::id()));
    File::create(&path)?;
    let store = DiagnosticsStore::with_persistence(1, &path, 4)?;
    let result = test(&store, &path);
    drop(store);
    fs::remove_file(path)?;
    result
}

fn cache(store: &DiagnosticsStore) -> MappedMutexGuard<'_, TailCache> {
    MutexGuard::map(store.inner.lock(), |state| {
        &mut state.persistence.as_mut().expect("persistent store").tail
    })
}

fn event(number: u64) -> DiagnosticsEvent {
    let mut event = DiagnosticsEvent::builder(
        DiagnosticsLevel::Warn,
        DiagnosticsSubsystem::Engine,
        "probe",
        format!("row-{number:02}"),
    )
    .timestamp_millis(100)
    .field("token", "private fixture")
    .build();
    event.id = format!("diag-{number}");
    event
}

fn query(limit: usize) -> DiagnosticsQuery {
    DiagnosticsQuery {
        limit,
        include_persisted: true,
        ..Default::default()
    }
}

#[test]
fn ten_readers_share_one_scan_until_expiry_or_window_growth() -> io::Result<()> {
    with_log("readers", |store, path| {
        let mut lines = String::new();
        for i in 10..22 {
            lines.push_str(&serde_json::to_string(&event(i))?);
            lines.push_str("\nmalformed\n");
        }
        fs::write(path, lines)?;
        let barrier = Barrier::new(10);
        thread::scope(|scope| {
            for _ in 0..10 {
                scope.spawn(|| {
                    barrier.wait();
                    let rows = store.query(&query(2));
                    assert_eq!(rows.len(), 2);
                    assert_eq!(rows[0].id, "diag-14");
                    assert_eq!(rows[1].id, "diag-15");
                    assert!(rows.iter().all(|row| row.fields[0].value == "<redacted>"));
                });
            }
        });
        assert_eq!(store.query(&query(1))[0].id, "diag-18");
        let mut filtered = query(1);
        filtered.search = Some("row-14".into());
        assert!(store.query(&filtered).is_empty());
        assert_eq!(cache(store).scans, 1);
        assert_eq!(store.query(&query(3))[0].id, "diag-10");
        assert_eq!(store.query(&query(usize::MAX)).len(), 12);
        assert_eq!(cache(store).scans, 2);
        cache(store).entry.as_mut().expect("warm tail").loaded -= MAX_AGE;
        assert_eq!(store.query(&query(1))[0].id, "diag-18");
        assert_eq!(cache(store).scans, 3);
        Ok(())
    })
}

#[test]
fn writes_compaction_and_clear_are_visible_immediately() -> io::Result<()> {
    with_log("writes", |store, path| {
        for i in 1..=5 {
            store.emit(event(i));
        }
        assert_eq!(store.query(&query(8)).len(), 5);
        store.emit(event(6));
        assert!(cache(store).entry.is_none());
        let rows = store.query(&query(8));
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0].id, "diag-3");
        assert_eq!(rows[3].id, "diag-6");
        assert_eq!(cache(store).scans, 2);
        // The persisted row wins a tie with the in-memory copy, including on a hit.
        let mut duplicate = event(6);
        duplicate.message = "persisted".into();
        fs::write(path, serde_json::to_vec(&duplicate)?)?;
        for _ in 0..2 {
            let rows = store.query(&query(8));
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].message, "persisted");
        }
        assert_eq!(cache(store).scans, 3);
        store.clear()?;
        assert!(cache(store).entry.is_none());
        assert!(store.query(&query(8)).is_empty());
        Ok(())
    })
}

#[test]
fn replacement_truncation_and_failures_never_serve_a_previous_tail() -> io::Result<()> {
    with_log("identity", |store, path| {
        fs::write(path, serde_json::to_vec(&event(1))?)?;
        assert_eq!(store.query(&query(8))[0].id, "diag-1");
        let replacement = path.with_extension("replacement");
        fs::write(&replacement, serde_json::to_vec(&event(2))?)?;
        File::options()
            .write(true)
            .open(&replacement)?
            .set_modified(fs::metadata(path)?.modified()?)?;
        fs::rename(replacement, path)?;
        assert_eq!(store.query(&query(8))[0].id, "diag-2");
        File::create(path)?;
        assert!(store.query(&query(8)).is_empty());
        fs::write(path, serde_json::to_vec(&event(3))?)?;
        assert_eq!(store.query(&query(8))[0].id, "diag-3");
        fs::remove_file(path)?;
        assert!(store.query(&query(8)).is_empty());
        assert!(cache(store).entry.is_none());

        let mut partial = serde_json::to_vec(&event(4))?;
        partial.extend_from_slice(b"\n\xff\n");
        fs::write(path, partial)?;
        assert_eq!(store.query(&query(8))[0].id, "diag-4");
        assert!(cache(store).entry.is_none());
        fs::write(path, serde_json::to_vec(&event(5))?)?;
        assert_eq!(cache(store).read(path, 8, false)[0].id, "diag-5");
        assert!(cache(store).entry.is_none());
        Ok(())
    })
}

#[test]
fn independent_stores_never_share_parsed_rows() -> io::Result<()> {
    with_log("first", |one, a| {
        with_log("second", |two, b| {
            fs::write(a, serde_json::to_vec(&event(1))?)?;
            fs::write(b, serde_json::to_vec(&event(2))?)?;
            assert_eq!(one.query(&query(1))[0].id, "diag-1");
            assert_eq!(two.query(&query(1))[0].id, "diag-2");
            two.clear()?;
            assert!(two.query(&query(1)).is_empty());
            assert_eq!(one.query(&query(1))[0].id, "diag-1");
            assert_eq!(cache(one).scans, 1);
            Ok(())
        })
    })
}

#[test]
fn oversized_queries_return_all_rows_without_retaining_them() -> io::Result<()> {
    with_log("bounds", |store, path| {
        let line = format!("{}\n", serde_json::to_string(&event(1))?);
        fs::write(path, line.repeat(MAX_ROWS + 1))?;
        let mut tail = cache(store);
        assert_eq!(tail.read(path, usize::MAX, true).len(), MAX_ROWS + 1);
        assert!(tail.entry.is_none());
        let big = "x".repeat(MAX_BYTES);
        let row = DiagnosticsEvent {
            adapter: Some(big),
            ..event(2)
        };
        fs::write(path, serde_json::to_vec(&row)?)?;
        assert_eq!(tail.read(path, 1, true)[0].id, "diag-2");
        assert!(tail.entry.is_none());
        Ok(())
    })
}
