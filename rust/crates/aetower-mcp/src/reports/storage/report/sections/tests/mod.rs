use super::super::{
    CleanupPathHolder, ColdBandRows, StorageIndexedFileRow, apply_active_cleanup_holders,
    hydrate_cold_data, repository_inventory_completeness, storage_item_next_step,
};
use super::*;
use std::{
    collections::BTreeMap,
    sync::{
        Barrier,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    thread,
};

fn volume() -> StorageVolumeState {
    StorageVolumeState {
        path: "/".into(),
        device_id: 1,
        filesystem_type: "apfs".into(),
        total_bytes: 4096,
        free_now_bytes: 25,
        available_bytes: 100,
        purgeable_bytes_estimate: 75,
        important_usage_available_bytes: None,
        opportunistic_usage_available_bytes: None,
        detail: String::new(),
    }
}

fn key(volume: StorageVolumeState) -> Key {
    Key::new(
        1,
        (2, 3),
        &["/repo".into()],
        vec![("/repo".into(), "head".into())],
        &[volume],
    )
}

fn sections() -> IndexReportSections {
    IndexReportSections {
        discovered_repository_count: 0,
        repository_inventory: Vec::new(),
        repository_inventory_coverage: Vec::new(),
        repository_inventory_completeness: repository_inventory_completeness(&[], false),
        growth_insights: None,
        cold_bands: None,
    }
}

#[test]
fn all_forecast_inputs_and_index_stamps_partition_reuse() {
    let base = key(volume());
    for changed in [
        StorageVolumeState {
            path: "/other".into(),
            ..volume()
        },
        StorageVolumeState {
            free_now_bytes: 26,
            ..volume()
        },
        StorageVolumeState {
            available_bytes: 101,
            ..volume()
        },
        StorageVolumeState {
            purgeable_bytes_estimate: 76,
            ..volume()
        },
        StorageVolumeState {
            important_usage_available_bytes: Some(0),
            ..volume()
        },
        StorageVolumeState {
            opportunistic_usage_available_bytes: Some(0),
            ..volume()
        },
    ] {
        assert!(base != key(changed));
    }
    assert!(
        base == key(StorageVolumeState {
            detail: "new label".into(),
            ..volume()
        })
    );
    assert!(
        base != Key {
            dirty_stamp: 2,
            ..key(volume())
        }
    );
    assert!(
        base != Key {
            generation: (2, 4),
            ..key(volume())
        }
    );
    assert!(
        base != Key {
            roots: vec!["/repo/".into()],
            ..key(volume())
        }
    );
    assert!(
        base != Key {
            repository_fingerprints: Vec::new(),
            ..key(volume())
        }
    );
}

#[test]
fn expiration_is_absolute_and_detects_clock_changes() {
    let memo = Memo::default();
    let start = Instant::now();
    let hit = |at, millis| memo.resolve(key(volume()), at, millis, sections).1;
    assert!(!hit(start, 100_000));
    assert!(hit(start + SECTIONS_TTL - Duration::from_nanos(1), 100_001));
    assert!(!hit(start + SECTIONS_TTL, 100_002));
    assert!(!hit(start + SECTIONS_TTL, 0));
    assert!(!hit(start + SECTIONS_TTL, 100_002));
}

#[test]
fn concurrent_reports_share_one_computation_outside_the_lock() {
    let memo = Memo::default();
    let calls = AtomicUsize::new(0);
    let start = Barrier::new(10);
    thread::scope(|scope| {
        for _ in 0..10 {
            scope.spawn(|| {
                start.wait();
                memo.resolve(key(volume()), Instant::now(), 1, || {
                    calls.fetch_add(1, Ordering::Relaxed);
                    sections()
                });
            });
        }
    });
    assert_eq!(calls.load(Ordering::Relaxed), 1);
}

#[test]
fn unrelated_probe_makes_progress_and_late_completion_cannot_replace_it() {
    let memo = Memo::default();
    let now = Instant::now();
    thread::scope(|scope| {
        let (entered, paused) = mpsc::channel();
        let (resume, wait) = mpsc::channel();
        let cache = &memo;
        let old = scope.spawn(move || {
            cache.resolve(key(volume()), now, 0, || {
                entered.send(()).unwrap();
                wait.recv().unwrap();
                sections()
            })
        });
        paused.recv().unwrap();
        let pinned = memo
            .0
            .try_lock()
            .expect("lock held during compute")
            .current
            .clone()
            .unwrap();
        let other = || {
            key(StorageVolumeState {
                free_now_bytes: 1,
                ..volume()
            })
        };
        assert!(!memo.resolve(other(), now, 0, sections).1);
        assert!(Arc::ptr_eq(&pinned, &memo.slot(key(volume()), now, 0)));
        resume.send(()).unwrap();
        assert!(!old.join().unwrap().1);
        assert!(memo.resolve(other(), now, 0, sections).1);
    });
}

#[test]
fn active_holders_are_added_and_removed_on_repeated_hits() {
    let memo = Memo::default();
    let now = Instant::now();
    let millis = 40_000_000_000;
    let path = "/Users/aetower-fixture/Library/Caches/example.log";
    let load = || {
        let row = StorageIndexedFileRow {
            path: path.into(),
            device: 42,
            inode: 77,
            file_id: "42:77".into(),
            source_root: "/Users/aetower-fixture".into(),
            repo_root: None,
            kind: "cold-file".into(),
            storage_role: "cold-data".into(),
            safety: "safe".into(),
            cleanup_tier: "safe".into(),
            logical_bytes: 1 << 28,
            physical_bytes: 1 << 28,
            modified_millis: Some(1),
            changed_millis: Some(1),
            accessed_millis: Some(1),
            birth_millis: None,
            is_directory: false,
            entries: 1,
            truncated: false,
            last_scan_millis: millis,
        };
        let band = ColdBandRows {
            id: "cold-1y",
            label: "Year".into(),
            min_age_days: 365,
            max_age_days: None,
            item_count: 1,
            total_bytes: row.physical_bytes,
            rows: vec![row],
        };
        IndexReportSections {
            cold_bands: Some(vec![band]),
            ..sections()
        }
    };
    for (hit, active) in [(false, false), (true, true), (true, false)] {
        let (raw, cached) = memo.resolve(key(volume()), now, millis, load);
        assert_eq!(cached, hit);
        let cold = hydrate_cold_data(raw.cold_bands.unwrap(), millis, |items| {
            assert!(items[0].cleanup_allowed, "{:?}", items[0].cleanup_blockers);
            let mut holders = BTreeMap::new();
            if active {
                holders.insert(
                    path.into(),
                    vec![CleanupPathHolder {
                        pid: 123,
                        command: "tail".into(),
                        fd: "3r".into(),
                    }],
                );
            }
            apply_active_cleanup_holders(items, &holders);
            items[0].next_step.clear();
        });
        let item = &cold.bands[0].top_items[0];
        assert_eq!(item.cleanup_allowed, !active);
        assert_eq!(item.default_cleanup_action == "manual_review", active);
        assert_eq!(
            item.evidence
                .iter()
                .any(|text| text.contains("tail pid 123")),
            active
        );
        assert_eq!(item.next_step, storage_item_next_step(item));
    }
}
