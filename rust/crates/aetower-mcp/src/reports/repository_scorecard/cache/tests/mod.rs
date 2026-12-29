use super::*;
use std::{
    os::unix::fs::symlink,
    sync::{Barrier, mpsc},
    thread,
    time::Instant,
};

const WAIT: Duration = Duration::from_secs(5);

struct TestDir(PathBuf);
impl TestDir {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let index = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("scorecard-{}-{index}", std::process::id()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn path(&self, report: &RepositoryScorecardReport) -> PathBuf {
        let key = scorecard_cache_lookup_key(report, &report.requested_mode);
        self.0.join(format!("{key}.json"))
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn fixture(commit: usize) -> RepositoryScorecardReport {
    let mut report = super::super::repository_scorecard_report_from_scorecard_json(
        "scorecard-fixture".into(),
        "https://github.com/example/widgets.git".into(),
        "public_api",
        r#"{"score":7}"#,
    )
    .unwrap();
    report.commit_sha = Some(commit.to_string());
    report.cache_key = Some(result_cache_key(&report));
    report
}

#[test]
fn fresh_stale_and_hard_age_boundaries_follow_the_saved_time() {
    let dir = TestDir::new();
    let report = fixture(1);
    let path = dir.path(&report);
    let start = current_millis();
    assert!(save(&dir.0, &path, start, &report, None).unwrap());
    for (age, status) in [
        (FRESH_MILLIS, "hit"),
        (FRESH_MILLIS + 1, "stale"),
        (HARD_MAX_MILLIS, "stale"),
    ] {
        let result = read(&path, &report, start + age).unwrap();
        assert_eq!(result.cache_status, status);
        assert!(result.cache_hit);
        assert_eq!(result.cached_at_millis, Some(start));
    }
    assert!(read(&path, &report, start - 1).is_none());
    assert!(read(&path, &report, start + HARD_MAX_MILLIS + 1).is_none());
}

#[test]
fn rejects_moved_records_and_inconsistent_inner_and_outer_identities() {
    let dir = TestDir::new();
    let now = current_millis();
    let a = fixture(1);
    let b = fixture(2);
    let path = dir.path(&a);
    assert!(save(&dir.0, &path, now, &a, None).unwrap());
    assert!(read(&path, &b, now).is_none());
    fs::copy(&path, dir.path(&b)).unwrap();
    assert!(read(&dir.path(&b), &b, now).is_none());
    let valid: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    for pointer in [
        "/repo_root",
        "/remote_url",
        "/commit_sha",
        "/requested_mode",
        "/report/owner",
        "/report/cache_key",
        "/report/mode",
        "/report/status",
    ] {
        let mut tampered = valid.clone();
        *tampered.pointer_mut(pointer).unwrap() = "different".into();
        fs::write(&path, serde_json::to_vec(&tampered).unwrap()).unwrap();
        assert!(read(&path, &a, now).is_none(), "{pointer}");
    }
}

#[test]
fn saves_retire_expired_and_overflow_records_only() {
    let dir = TestDir::new();
    let old = fixture(0);
    let unrelated = dir.0.join("0123456789abcdef.json");
    let link = dir.0.join("ffffffffffffffff.json");
    let folder = dir.0.join("aaaaaaaaaaaaaaaa.json");
    let notes = dir.0.join("notes.json");
    fs::write(&unrelated, "{}").unwrap();
    fs::write(&notes, "kept").unwrap();
    symlink(&notes, &link).unwrap();
    fs::create_dir(&folder).unwrap();
    assert!(save(&dir.0, &dir.path(&old), current_millis(), &old, None).unwrap());
    let now = current_millis() + HARD_MAX_MILLIS + 1000;
    for i in 1..=MAX_RECORDS + 3 {
        let report = fixture(i);
        let path = dir.path(&report);
        assert!(save(&dir.0, &path, now, &report, None).unwrap());
        assert!(path.exists());
        assert!(!dir.path(&old).exists());
    }
    let retained = fs::read_dir(&dir.0)
        .unwrap()
        .filter(|file| record(&file.as_ref().unwrap().path()).is_some())
        .count();
    assert!(retained > 1 && retained <= MAX_RECORDS);
    assert_eq!(fs::read_to_string(unrelated).unwrap(), "{}");
    assert!(folder.is_dir());
    assert!(link.is_symlink());
    assert_eq!(fs::read_to_string(link).unwrap(), "kept");
}

#[test]
fn replacement_preserves_open_readers_and_never_exposes_partial_json() {
    let dir = TestDir::new();
    let report = fixture(0);
    let path = dir.path(&report);
    let now = current_millis();
    assert!(save(&dir.0, &path, now, &report, None).unwrap());
    let original = File::open(&path).unwrap();
    let start = Barrier::new(3);
    thread::scope(|scope| {
        for score in [1.0, 2.0] {
            let mut update = report.clone();
            update.score = Some(score);
            let (start, dir, path) = (&start, &dir, &path);
            scope.spawn(move || {
                start.wait();
                for _ in 0..10 {
                    let stamp = FileStamp::read(path).unwrap();
                    save(&dir.0, path, now, &update, stamp).unwrap();
                }
            });
        }
        start.wait();
        for _ in 0..30 {
            let score = read(&path, &report, now).unwrap().score.unwrap();
            assert!([1.0, 2.0, 7.0].contains(&score));
        }
    });
    let previous: Record = serde_json::from_reader(original).unwrap();
    assert_eq!(previous.report.score, Some(7.0));
    assert_ne!(read(&path, &report, now).unwrap().score, Some(7.0));
    assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
}

#[test]
fn failed_publication_preserves_destination_and_cleans_the_temporary_file() {
    let dir = TestDir::new();
    let report = fixture(0);
    let path = dir.path(&report);
    let result = load_or_fetch(&dir.0, report, WAIT, false, |_| {
        fs::create_dir(&path).unwrap();
        fixture(0)
    });
    assert_eq!(result.cache_status, "write_failed");
    assert!(path.is_dir());
    assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
}

#[test]
fn older_miss_finishing_after_refresh_cannot_replace_the_new_generation() {
    let dir = TestDir::new();
    let (release, resume) = mpsc::channel();
    let (entered, started) = mpsc::channel();
    thread::scope(|scope| {
        let dir = &dir;
        let first = scope.spawn(move || {
            load_or_fetch(&dir.0, fixture(0), WAIT, false, |mut base| {
                entered.send(()).unwrap();
                resume.recv_timeout(WAIT).unwrap();
                base.cache_key = Some(result_cache_key(&base));
                base
            })
        });
        started.recv_timeout(WAIT).unwrap();
        let refreshed = load_or_fetch(&dir.0, fixture(0), WAIT, true, |_| {
            let mut fresh = fixture(0);
            fresh.score = Some(3.0);
            fresh
        });
        assert_eq!(refreshed.cache_status, "saved");
        release.send(()).unwrap();
        let result = first.join().unwrap();
        assert_eq!(result.cache_status, "miss");
        assert!(result.cached_at_millis.is_none());
    });
    let hit = load_or_fetch(&dir.0, fixture(0), WAIT, false, |_| panic!("cache miss"));
    assert_eq!(hit.score, Some(3.0));
    assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
}

#[test]
fn saturated_registry_keeps_existing_waiters_and_does_not_retain_overflow() {
    let mut active = HashMap::new();
    let key = |n: usize| {
        Arc::new(RequestKey {
            dir: PathBuf::from("cache"),
            repo_root: "fixture".into(),
            remote_url: "origin".into(),
            commit_sha: Some(n.to_string()),
            requested_mode: "auto".into(),
            timeout: WAIT,
            refresh: false,
        })
    };
    let first = Request::reserve(&mut active, &key(0));
    for i in 1..MAX_ACTIVE {
        Request::reserve(&mut active, &key(i));
    }
    let overflow = Request::reserve(&mut active, &key(MAX_ACTIVE));
    assert_eq!(active.len(), MAX_ACTIVE);
    assert_eq!(Arc::strong_count(&overflow), 1);
    assert!(Arc::ptr_eq(&first, &Request::reserve(&mut active, &key(0))));
}

#[test]
fn only_matching_active_misses_share_work_and_failures_are_retried() {
    let dir = TestDir::new();
    let calls = AtomicU64::new(0);
    let (entered, started) = mpsc::channel();
    let (release, resume) = mpsc::channel();
    let failure = |mut base: RepositoryScorecardReport| {
        base.status = "timeout".into();
        base
    };
    thread::scope(|scope| {
        let (dir, calls) = (&dir, &calls);
        let first = scope.spawn(move || {
            load_or_fetch(&dir.0, fixture(0), WAIT, false, |_| {
                calls.fetch_add(1, Ordering::Relaxed);
                entered.send(()).unwrap();
                resume.recv_timeout(WAIT).unwrap();
                fixture(0)
            })
        });
        started.recv_timeout(WAIT).unwrap();
        let short = load_or_fetch(&dir.0, fixture(0), Duration::from_secs(1), false, failure);
        assert_eq!(short.status, "timeout");
        let refresh = load_or_fetch(&dir.0, fixture(0), WAIT, true, failure);
        assert_eq!(refresh.cache_status, "refresh");
        let other = load_or_fetch(&dir.0, fixture(1), WAIT, false, failure);
        assert_eq!(other.status, "timeout");
        let second = scope.spawn(move || {
            load_or_fetch(&dir.0, fixture(0), WAIT, false, |_| {
                calls.fetch_add(1, Ordering::Relaxed);
                fixture(0)
            })
        });
        let start = Instant::now();
        while !ACTIVE
            .lock()
            .unwrap()
            .iter()
            .any(|(key, slot)| key.dir == dir.0 && Arc::strong_count(slot) == 3)
        {
            assert!(start.elapsed() < WAIT);
            thread::yield_now();
        }
        release.send(()).unwrap();
        assert_eq!(first.join().unwrap().cache_status, "saved");
        assert_eq!(second.join().unwrap().cache_status, "saved");
    });
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    assert!(!ACTIVE.lock().unwrap().keys().any(|key| key.dir == dir.0));
    let retried = load_or_fetch(&dir.0, fixture(1), WAIT, false, |_| fixture(1));
    assert_eq!(retried.cache_status, "saved");
}
