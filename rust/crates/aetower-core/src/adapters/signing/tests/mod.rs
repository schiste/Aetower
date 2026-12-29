use super::*;
use std::{
    fs,
    path::PathBuf,
    sync::{
        Barrier,
        atomic::{AtomicUsize, Ordering},
    },
};

struct Executable(PathBuf);

impl Executable {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "aetower-signing-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::File::create_new(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &str {
        self.0.to_str().unwrap()
    }

    fn identity(&self) -> ExecutableIdentity {
        ExecutableIdentity::read(self.path()).unwrap()
    }
}

impl Drop for Executable {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn entity(path: &str) -> EntitySnapshot {
    EntitySnapshot {
        executable_path: Some(path.to_owned()),
        signing_classification: "unresolved".into(),
        ..Default::default()
    }
}

#[test]
fn only_distinct_background_misses_spend_the_budget() {
    let cache = Arc::<Cache>::default();
    let mut pass = SigningPass::new(Arc::clone(&cache));
    let files = std::array::from_fn::<_, 5, _>(|_| Executable::new());
    for file in &files[..4] {
        let mut item = entity(file.path());
        pass.enrich_with(&mut item, |_| {
            assert!(cache.0.try_lock().is_some(), "lock held across codesign");
            Ok(("adhoc".into(), true))
        });
        let mut duplicate = entity(file.path());
        pass.enrich_with(&mut duplicate, |_| panic!("duplicate lookup"));
        assert_eq!(duplicate.signing_classification, "adhoc");
        assert!(duplicate.is_adhoc);
    }

    let mut deferred = entity(files[4].path());
    pass.enrich_with(&mut deferred, |_| panic!("background budget exceeded"));
    assert_eq!(deferred.signing_classification, "unresolved");
    deferred.network_connections.push(Default::default());
    pass.enrich_with(&mut deferred, |_| Ok(("unsigned".into(), false)));
    assert_eq!(deferred.signing_classification, "unsigned");
    assert!(super::super::entity_is_reputation_candidate(&deferred));

    let mut next = SigningPass::new(cache);
    next.enrich_with(&mut entity(files[4].path()), |_| {
        panic!("lost cached verdict")
    });
    assert_eq!(next.remaining, 4);
}

#[test]
fn failed_lookups_are_unknown_and_retry_only_on_a_later_tick() {
    let cache = Arc::<Cache>::default();
    let mut pass = SigningPass::new(Arc::clone(&cache));
    let file = Executable::new();
    let mut item = entity(file.path());
    item.network_connections.push(Default::default());
    item.is_adhoc = true;
    pass.enrich_with(&mut item, |_| Err(ErrorKind::NotFound.into()));
    assert!(cache.0.lock().entries.is_empty());
    assert_eq!(item.signing_classification, "unknown");
    assert!(!super::super::entity_is_reputation_candidate(&item));
    pass.enrich_with(&mut item, |_| panic!("retried failed path in same tick"));
    assert_eq!(pass.remaining, 4);
    SigningPass::new(cache).enrich_with(&mut item, |_| Ok(("developer_id".into(), false)));
    assert_eq!(item.signing_classification, "developer_id");
}

#[test]
fn replacements_edits_and_missing_files_never_inherit_a_verdict() {
    let file = Executable::new();
    let original = file.identity();
    let mut item = entity(file.path());
    let mut pass = SigningPass::new(Arc::default());
    assert_eq!(
        pass.enrich_with(&mut item, |_| Ok(("adhoc".into(), true))),
        Some(original)
    );
    let replacement = Executable::new();
    fs::rename(&replacement.0, &file.0).unwrap();
    let replaced = file.identity();
    assert_ne!(original.inode, replaced.inode);
    assert_eq!(
        pass.enrich_with(&mut item, |_| Ok(("developer_id".into(), false))),
        Some(replaced)
    );
    assert_eq!(item.signing_classification, "developer_id");
    fs::write(&file.0, b"edited").unwrap();
    assert_ne!(replaced, file.identity());
    assert_eq!(
        pass.enrich_with(&mut item, |_| Ok(("unsigned".into(), false))),
        Some(file.identity())
    );
    fs::remove_file(&file.0).unwrap();
    assert_eq!(
        pass.enrich_with(&mut item, |_| panic!("missing executable")),
        None
    );
    assert_eq!(item.signing_classification, "unknown");
    assert!(!item.is_adhoc);
}

#[test]
fn replacing_file_during_probe_drops_result_before_publication() {
    let cache = Arc::<Cache>::default();
    let file = Executable::new();
    let mut item = entity(file.path());
    let mut pass = SigningPass::new(Arc::clone(&cache));
    let identity = pass.enrich_with(&mut item, |path| {
        fs::rename(&Executable::new().0, path)?;
        Ok(("unsigned".into(), false))
    });
    assert_eq!(identity, None);
    assert_eq!(item.signing_classification, "unknown");
    assert!(cache.0.lock().entries.is_empty());
    assert_eq!(
        SigningPass::new(cache).enrich_with(&mut item, |_| Ok(("adhoc".into(), true))),
        Some(file.identity())
    );
}

#[test]
fn ten_concurrent_passes_share_one_probe_and_one_budget_unit() {
    let cache = Arc::<Cache>::default();
    let file = Executable::new();
    let id = file.identity();
    let barrier = Barrier::new(10);
    let probes = AtomicUsize::new(0);
    let spent = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..10 {
            scope.spawn(|| {
                let mut pass = SigningPass::new(Arc::clone(&cache));
                let mut item = entity(file.path());
                barrier.wait();
                let signed = pass.enrich_with(&mut item, |_| {
                    probes.fetch_add(1, Ordering::Relaxed);
                    // Pin the probe until all ten callers hold this same slot.
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while Arc::strong_count(&cache.0.lock().entries[&id]) < 11 {
                        assert!(Instant::now() < deadline);
                        std::thread::yield_now();
                    }
                    Ok(("adhoc".into(), true))
                });
                assert_eq!(signed, Some(id));
                assert!(item.is_adhoc);
                spent.fetch_add(
                    MAX_BACKGROUND_SIGNING_PER_TICK - pass.remaining,
                    Ordering::Relaxed,
                );
            });
        }
    });
    assert_eq!(probes.load(Ordering::Relaxed), 1);
    assert_eq!(spent.load(Ordering::Relaxed), 1);
}

#[test]
fn hits_do_not_extend_expiration_and_eviction_preserves_busy_slots() {
    let mut slots = Slots::default();
    let start = Instant::now();
    let file = Executable::new();
    let id = file.identity();
    let busy = slots.slot(id, start, true).unwrap();
    let make_id = |n: u64| ExecutableIdentity { size: n, ..id };
    for n in 1..=CAPACITY as u64 {
        let key = make_id(n);
        let slot = slots.slot(key, start, true).unwrap();
        slot.set(Some(("developer_id".into(), false))).unwrap();
        slots.finish(key, &slot, true, start);
    }
    assert_eq!(slots.entries.len(), CAPACITY);
    assert_eq!(slots.completed.len(), CAPACITY - 1);
    assert!(!slots.entries.contains_key(&make_id(1)));
    let before = start + SIGNING_TTL - Duration::from_nanos(1);
    assert!(slots.slot(make_id(2), before, false).is_some());
    assert!(slots.slot(make_id(2), start + SIGNING_TTL, false).is_none());
    assert_eq!(slots.entries.len(), 1);
    assert!(Arc::ptr_eq(&busy, &slots.entries[&id]));
}

fn probe(script: &str) -> io::Result<Probe> {
    let mut command = Command::new("/bin/sh");
    command.args(["-c", script]);
    Probe::start(command)
}

#[test]
fn verdict_uses_complete_stderr_and_exit_status() -> io::Result<()> {
    for (script, class, adhoc) in [
        (
            "head -c 200000 /dev/zero >&2; printf '\\nAuthority=Developer ID Application: Example\\n' >&2",
            "developer_id",
            false,
        ),
        ("echo Authority=ignored; exit 0", "adhoc", true),
        ("exit 1", "unsigned", false),
    ] {
        let verdict = probe(script)?.verdict(Instant::now() + Duration::from_secs(3))?;
        assert_eq!(verdict, (class.to_owned(), adhoc));
    }
    Ok(())
}

#[test]
fn timed_out_and_oversized_probes_are_reaped() -> io::Result<()> {
    for (script, timeout, kind) in [
        ("exec sleep 10", 80, ErrorKind::TimedOut),
        ("exec 2>&-; exec sleep 10", 80, ErrorKind::TimedOut),
        ("exec yes line >&2", 3000, ErrorKind::InvalidData),
    ] {
        let child = probe(script)?;
        #[cfg(target_os = "linux")]
        let pid = child.child.id();
        let started = Instant::now();
        let result = child.verdict(started + Duration::from_millis(timeout));
        assert_eq!(result.unwrap_err().kind(), kind);
        assert!(started.elapsed() < Duration::from_secs(5));
        #[cfg(target_os = "linux")]
        assert!(!std::path::Path::new(&format!("/proc/{pid}")).exists());
    }
    Ok(())
}

#[test]
fn inherited_writer_cannot_hold_an_exited_probe_open() -> io::Result<()> {
    let (stderr, _writer) = UnixStream::pair()?;
    stderr.set_nonblocking(true)?;
    let mut child = Command::new("/bin/sh").args(["-c", "exit 0"]).spawn()?;
    child.wait()?;
    let result = Probe { child, stderr }.verdict(Instant::now() + Duration::from_millis(50));
    assert_eq!(result.unwrap_err().kind(), ErrorKind::TimedOut);
    Ok(())
}
