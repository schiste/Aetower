//! One opt-in task per engine. Only the adapter publishes results. A worker
//! never owns adapter state, and cannot acquire the API key after revocation.
use std::{
    collections::HashMap,
    sync::Arc,
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use aetower_diagnostics::{
    DiagnosticsEvent, DiagnosticsLevel, DiagnosticsStore, DiagnosticsSubsystem,
};
use aetower_model::{BinaryReputation, EntitySnapshot};
use aetower_reputation::{RateLimiter, ReputationOutcome, VtClient, hash_file, permalink_for};

use super::{entity_is_reputation_candidate, signing::ExecutableIdentity};

// At one lookup per 16 seconds, a full cold pass fits inside the shorter TTL.
const CAPACITY: usize = 128;
const FOUND_TTL: Duration = Duration::from_secs(24 * 60 * 60);
const UNKNOWN_TTL: Duration = Duration::from_secs(60 * 60);

struct Entry {
    verdict: BinaryReputation,
    expires_at: Instant,
    last_used: Instant,
}

#[derive(Default)]
struct VerdictCache {
    entries: HashMap<ExecutableIdentity, Entry>,
}

impl VerdictCache {
    fn get(&mut self, identity: ExecutableIdentity, now: Instant) -> Option<BinaryReputation> {
        let entry = self.entries.get_mut(&identity)?;
        if now >= entry.expires_at {
            self.entries.remove(&identity);
            return None;
        }
        entry.last_used = now;
        Some(entry.verdict.clone())
    }

    fn insert(
        &mut self,
        identity: ExecutableIdentity,
        verdict: BinaryReputation,
        expires_at: Instant,
        now: Instant,
    ) {
        if now >= expires_at {
            return;
        }
        self.entries.retain(|_, entry| entry.expires_at > now);
        if self.entries.len() >= CAPACITY
            && !self.entries.contains_key(&identity)
            && let Some((&oldest, _)) = self.entries.iter().min_by_key(|(_, entry)| entry.last_used)
        {
            self.entries.remove(&oldest);
        }
        self.entries.insert(
            identity,
            Entry {
                verdict,
                expires_at,
                last_used: now,
            },
        );
    }
}

pub(super) struct Candidates {
    enabled: bool,
    rows: Vec<(usize, ExecutableIdentity)>,
}

impl Candidates {
    pub(super) fn observe(
        &mut self,
        index: usize,
        entity: &mut EntitySnapshot,
        signed: Option<ExecutableIdentity>,
    ) {
        entity.binary_reputation = None;
        if self.enabled
            && entity_is_reputation_candidate(entity)
            && let Some(identity) = signed
        {
            self.rows.push((index, identity));
        }
    }

    pub(super) fn verify(&mut self, entities: &[EntitySnapshot]) {
        self.rows.retain(|&(index, identity)| {
            entities[index]
                .executable_path
                .as_deref()
                .and_then(ExecutableIdentity::read)
                == Some(identity)
        });
    }
}

#[derive(Default)]
pub(super) struct Reputation {
    running: bool,
    api_key: Option<String>,
    last_request_millis: u64,
    cache: VerdictCache,
    pending: Option<Lookup>,
}

pub(super) struct Lookup {
    // Each job gets a fresh allocation, even after re-enabling the same key.
    consent: Option<Arc<str>>,
    worker: JoinHandle<Option<Response>>,
}

struct Response {
    identity: ExecutableIdentity,
    started: Instant,
    sha256: String,
    now: u64,
    outcome: ReputationOutcome,
}

impl Lookup {
    fn join(self, diagnostics: Option<&DiagnosticsStore>) -> Option<Response> {
        match self.worker.join() {
            // Consent can change after the worker returns but before this tick.
            Ok(response) if self.consent.is_some() => response,
            Ok(_) => None,
            Err(_) => {
                worker_failure(diagnostics, "Binary reputation worker panicked.");
                None
            }
        }
    }

    pub(super) fn discard(self, diagnostics: Option<&DiagnosticsStore>) {
        drop(self.join(diagnostics));
    }
}

fn worker_failure(diagnostics: Option<&DiagnosticsStore>, message: &'static str) {
    if let Some(store) = diagnostics {
        store.emit(
            DiagnosticsEvent::builder(
                DiagnosticsLevel::Warn,
                DiagnosticsSubsystem::Engine,
                "binary-reputation-worker-failed",
                message,
            )
            .build(),
        );
    } else {
        eprintln!("{message}");
    }
}

impl Reputation {
    pub(super) fn configure(&mut self, enabled: bool, key: &str) {
        let key = key.trim();
        let key = (enabled && !key.is_empty()).then_some(key);
        if self.api_key.as_deref() != key {
            self.invalidate();
            self.api_key = key.map(str::to_owned);
        }
    }

    pub(super) fn start(&mut self) {
        self.running = true;
    }

    pub(super) fn stop(&mut self) -> Option<Lookup> {
        self.running = false;
        self.invalidate();
        self.pending.take()
    }

    fn invalidate(&mut self) {
        self.cache.entries.clear();
        if let Some(task) = &mut self.pending {
            task.consent = None;
        }
    }

    pub(super) fn candidates(&self) -> Candidates {
        Candidates {
            enabled: self.running && self.api_key.is_some(),
            rows: Vec::new(),
        }
    }

    pub(super) fn enrich(
        &mut self,
        entities: &mut [EntitySnapshot],
        candidates: Candidates,
        diagnostics: Option<&DiagnosticsStore>,
        now: u64,
    ) {
        if self
            .pending
            .as_ref()
            .is_some_and(|job| job.worker.is_finished())
        {
            self.collect(&candidates, diagnostics);
        }
        if !self.running || self.api_key.is_none() {
            return;
        }

        let mut candidate = None;
        for (index, identity) in candidates.rows {
            let entity = &mut entities[index];
            if let Some(verdict) = self.cache.get(identity, Instant::now()) {
                entity.binary_reputation = Some(verdict);
            } else if candidate.is_none() {
                candidate = Some((index, identity));
            }
        }
        if let Some((index, identity)) = candidate
            && let Some(path) = entities[index].executable_path.as_deref()
            && self
                .schedule(path, identity, now, hash_file, move |key| {
                    let client = VtClient::new(key);
                    move |hash: &str| client.lookup(hash, now)
                })
                .is_err()
        {
            worker_failure(diagnostics, "Could not start binary reputation worker.");
        }
    }

    fn schedule<Request>(
        &mut self,
        path: &str,
        identity: ExecutableIdentity,
        now: u64,
        hash: impl FnOnce(&str) -> Option<String> + Send + 'static,
        prepare: impl FnOnce(String) -> Request + Send + 'static,
    ) -> std::io::Result<()>
    where
        Request: FnOnce(&str) -> ReputationOutcome,
    {
        let Some(key) = self.api_key.as_deref() else {
            return Ok(());
        };
        if !self.running
            || self.pending.is_some()
            || !RateLimiter::default().ready(self.last_request_millis, now)
        {
            return Ok(());
        }
        let consent: Arc<str> = Arc::from(key);
        let permission = Arc::downgrade(&consent);
        let path = path.to_owned();
        let started = Instant::now();
        let worker = thread::Builder::new()
            .name("binary-reputation".into())
            .spawn(move || {
                permission.upgrade()?;
                if ExecutableIdentity::read(&path)? != identity {
                    return None;
                }
                let sha256 = hash(&path)?;
                if ExecutableIdentity::read(&path)? != identity {
                    return None;
                }
                let request = prepare(permission.upgrade()?.to_string());
                permission.upgrade()?;
                let outcome = request(&sha256);
                permission.upgrade()?;
                Some(Response {
                    identity,
                    started,
                    sha256,
                    now,
                    outcome,
                })
            })?;
        self.last_request_millis = now;
        self.pending = Some(Lookup {
            consent: Some(consent),
            worker,
        });
        Ok(())
    }

    fn collect(&mut self, candidates: &Candidates, diagnostics: Option<&DiagnosticsStore>) {
        let Some(job) = self.pending.take() else {
            return;
        };
        let Some(response) = job.join(diagnostics) else {
            return;
        };
        let Response {
            identity,
            started,
            sha256,
            now,
            outcome,
        } = response;
        // A reply is useful only for the same, still eligible executable.
        if !candidates
            .rows
            .iter()
            .any(|&(_, current)| current == identity)
        {
            return;
        }
        let (verdict, ttl) = match outcome {
            ReputationOutcome::Found(verdict) => {
                if let Some(diagnostics) = diagnostics {
                    let detections = verdict.malicious.saturating_add(verdict.suspicious);
                    diagnostics.emit(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Info,
                            DiagnosticsSubsystem::Engine,
                            "binary-reputation",
                            "VirusTotal reputation resolved for a risky binary.",
                        )
                        .timestamp_millis(now)
                        .field("sha256", sha256)
                        .field(
                            "detections",
                            format!("{detections}/{}", verdict.total_engines),
                        )
                        .build(),
                    );
                }
                (verdict, FOUND_TTL)
            }
            ReputationOutcome::Unknown => (
                BinaryReputation {
                    permalink: permalink_for(&sha256),
                    sha256,
                    checked_at_millis: now,
                    ..Default::default()
                },
                UNKNOWN_TTL,
            ),
            ReputationOutcome::RateLimited | ReputationOutcome::Error(_) => return,
        };
        self.cache
            .insert(identity, verdict, started + ttl, Instant::now());
    }
}

impl Drop for Reputation {
    fn drop(&mut self) {
        if let Some(lookup) = self.stop() {
            lookup.discard(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf, sync::mpsc};

    const WAIT: Duration = Duration::from_secs(5);
    const FILE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml");

    fn identity() -> ExecutableIdentity {
        ExecutableIdentity::read(FILE).unwrap()
    }

    fn candidates() -> Candidates {
        Candidates {
            enabled: true,
            rows: vec![(0, identity())],
        }
    }

    fn enabled() -> Reputation {
        let mut state = Reputation::default();
        state.configure(true, "first");
        state.start();
        state
    }

    fn fake_hash(_: &str) -> Option<String> {
        Some("digest".to_owned())
    }

    fn schedule_unknown(state: &mut Reputation, now: u64) {
        state
            .schedule(FILE, identity(), now, fake_hash, |_| {
                |_: &str| ReputationOutcome::Unknown
            })
            .unwrap();
    }

    fn wait_for_reply(state: &Reputation) {
        let start = Instant::now();
        while !state.pending.as_ref().unwrap().worker.is_finished() {
            assert!(start.elapsed() < WAIT);
            thread::yield_now();
        }
    }

    struct TestFile(PathBuf);

    impl TestFile {
        fn new(label: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "reputation-{}-{:?}-{label}",
                std::process::id(),
                thread::current().id()
            ));
            fs::File::create_new(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &str {
            self.0.to_str().unwrap()
        }
    }

    impl Drop for TestFile {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    #[test]
    fn positive_and_unknown_entries_expire_without_sliding_on_reads() {
        for (outcome, ttl) in [
            (
                ReputationOutcome::Found(BinaryReputation::default()),
                FOUND_TTL,
            ),
            (ReputationOutcome::Unknown, UNKNOWN_TTL),
        ] {
            let mut state = enabled();
            let start = Instant::now();
            state
                .schedule(FILE, identity(), 1, fake_hash, |_| move |_: &str| outcome)
                .unwrap();
            let end = Instant::now();
            state.collect(&candidates(), None);
            let expiry = state.cache.entries[&identity()].expires_at;
            assert!((start + ttl..=end + ttl).contains(&expiry));
            assert!(
                state
                    .cache
                    .get(identity(), expiry - Duration::from_nanos(1))
                    .is_some()
            );
            assert!(state.cache.get(identity(), expiry).is_none());
            assert!(state.cache.entries.is_empty());
        }
    }

    #[test]
    fn only_verified_eligible_rows_share_a_cached_reply_until_opt_out() {
        let mut state = enabled();
        schedule_unknown(&mut state, 1);
        wait_for_reply(&state);
        let connected = EntitySnapshot {
            executable_path: Some(FILE.to_owned()),
            signing_classification: "unsigned".into(),
            network_connections: vec![Default::default()],
            ..Default::default()
        };
        let mut entities = vec![connected; 5];
        entities[1].signing_classification = "adhoc".into();
        entities[2].signing_classification = "signed".into();
        entities[3].network_connections.clear();
        for enabled in [true, false] {
            state.configure(enabled, "first");
            let mut candidates = state.candidates();
            for (index, entity) in entities.iter_mut().enumerate() {
                let signed = (index != 4).then(identity);
                candidates.observe(index, entity, signed);
            }
            candidates.verify(&entities);
            state.enrich(&mut entities, candidates, None, 2);
            for (index, entity) in entities.iter().enumerate() {
                assert_eq!(
                    entity.binary_reputation.as_ref().map(|r| r.sha256.as_str()),
                    (enabled && index < 2).then_some("digest")
                );
            }
            assert!(state.pending.is_none());
        }
    }

    #[test]
    fn transient_failures_are_never_cached() {
        for outcome in [
            ReputationOutcome::RateLimited,
            ReputationOutcome::Error("offline".into()),
        ] {
            let mut state = enabled();
            state
                .schedule(FILE, identity(), 1, fake_hash, |_| move |_: &str| outcome)
                .unwrap();
            state.collect(&candidates(), None);
            assert!(state.cache.entries.is_empty());
            schedule_unknown(&mut state, 2);
            assert!(state.pending.is_none());
        }
    }

    #[test]
    fn capacity_evicts_the_least_recently_used_identity() {
        let file = TestFile::new("sizes");
        let writer = fs::File::options().write(true).open(&file.0).unwrap();
        let ids = (0..=CAPACITY)
            .map(|size| {
                writer.set_len(size as u64).unwrap();
                ExecutableIdentity::read(file.path()).unwrap()
            })
            .collect::<Vec<_>>();
        let mut cache = VerdictCache::default();
        let start = Instant::now();
        for (index, &id) in ids[..CAPACITY].iter().enumerate() {
            cache.insert(
                id,
                BinaryReputation::default(),
                start + FOUND_TTL,
                start + Duration::from_millis(index as u64),
            );
        }
        let now = start + Duration::from_secs(60);
        assert!(cache.get(ids[0], now).is_some());
        cache.insert(
            ids[CAPACITY],
            BinaryReputation::default(),
            now + FOUND_TTL,
            now,
        );
        assert_eq!(cache.entries.len(), CAPACITY);
        assert!(cache.entries.contains_key(&ids[0]));
        assert!(!cache.entries.contains_key(&ids[1]));
    }

    #[test]
    fn replacement_during_hash_prevents_the_request() {
        let original = TestFile::new("hash");
        let replacement = TestFile::new("new");
        let signed = ExecutableIdentity::read(original.path()).unwrap();
        let (sent, requests) = mpsc::channel();
        let mut state = enabled();
        state
            .schedule(
                original.path(),
                signed,
                1,
                move |path| {
                    fs::rename(&replacement.0, path).unwrap();
                    fake_hash(path)
                },
                move |_| {
                    move |_: &str| {
                        sent.send(()).unwrap();
                        ReputationOutcome::Unknown
                    }
                },
            )
            .unwrap();
        state.collect(&candidates(), None);
        assert!(requests.try_recv().is_err());
        assert_ne!(ExecutableIdentity::read(original.path()), Some(signed));
    }

    #[test]
    fn replacement_before_publication_discards_reply_and_stale_entity_value() {
        let original = TestFile::new("publish");
        let replacement = TestFile::new("new");
        let signed = ExecutableIdentity::read(original.path()).unwrap();
        let mut state = enabled();
        state
            .schedule(original.path(), signed, 1, fake_hash, |_| {
                |_: &str| ReputationOutcome::Found(BinaryReputation::default())
            })
            .unwrap();
        wait_for_reply(&state);
        let mut entities = [EntitySnapshot {
            executable_path: Some(original.path().to_owned()),
            binary_reputation: Some(BinaryReputation::default()),
            signing_classification: "unsigned".into(),
            network_connections: vec![Default::default()],
            ..Default::default()
        }];
        let mut current = state.candidates();
        current.observe(0, &mut entities[0], Some(signed));
        assert_eq!(current.rows.len(), 1);
        fs::rename(&replacement.0, &original.0).unwrap();
        current.verify(&entities);
        let diagnostics = DiagnosticsStore::new(4);
        state.enrich(&mut entities, current, Some(&diagnostics), 2);
        assert!(state.pending.is_none());
        assert!(entities[0].binary_reputation.is_none());
        assert!(state.cache.entries.is_empty());
        assert!(diagnostics.recent(4).is_empty());
    }

    #[test]
    fn opt_out_during_hash_prevents_request_even_after_reenable() {
        let mut state = enabled();
        let (entered, hashing) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        let (sent, requests) = mpsc::channel();
        state
            .schedule(
                FILE,
                identity(),
                1,
                move |path| {
                    entered.send(()).unwrap();
                    resume.recv_timeout(WAIT).unwrap();
                    fake_hash(path)
                },
                move |_| {
                    move |_: &str| {
                        sent.send(()).unwrap();
                        ReputationOutcome::Unknown
                    }
                },
            )
            .unwrap();
        hashing.recv_timeout(WAIT).unwrap();
        schedule_unknown(&mut state, 90_000);
        assert_eq!(state.last_request_millis, 1);
        state.configure(false, "first");
        assert!(state.api_key.is_none());
        state.configure(true, "first");
        release.send(()).unwrap();
        state.collect(&candidates(), None);
        assert!(requests.try_recv().is_err());
        assert!(state.cache.entries.is_empty());
    }

    #[test]
    fn rekey_before_publication_discards_reply_and_cached_verdicts() {
        let mut state = enabled();
        let diagnostics = DiagnosticsStore::new(4);
        schedule_unknown(&mut state, 1);
        state.collect(&candidates(), None);
        assert_eq!(state.cache.entries[&identity()].verdict.sha256, "digest");
        state.configure(true, " first ");
        assert_eq!(state.cache.entries.len(), 1);
        schedule_unknown(&mut state, 2);
        assert!(state.pending.is_none());
        state
            .schedule(FILE, identity(), 20_000, fake_hash, |_| {
                |_: &str| ReputationOutcome::Found(BinaryReputation::default())
            })
            .unwrap();
        wait_for_reply(&state);
        state.configure(true, "second");
        state.collect(&candidates(), Some(&diagnostics));
        assert!(diagnostics.recent(4).is_empty());
        assert!(state.cache.entries.is_empty());
    }

    #[test]
    fn stop_invalidates_in_flight_response_and_denies_new_jobs_until_restart() {
        let mut state = enabled();
        let (entered, requesting) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        state
            .schedule(FILE, identity(), 1, fake_hash, move |_| {
                move |_: &str| {
                    entered.send(()).unwrap();
                    resume.recv_timeout(WAIT).unwrap();
                    ReputationOutcome::Unknown
                }
            })
            .unwrap();
        requesting.recv_timeout(WAIT).unwrap();
        let job = state.stop().unwrap();
        release.send(()).unwrap();
        assert!(job.worker.join().unwrap().is_none());
        schedule_unknown(&mut state, 20_000);
        assert!(state.pending.is_none());
        state.start();
        schedule_unknown(&mut state, 20_000);
        state.collect(&candidates(), None);
        assert_eq!(
            state.cache.entries[&identity()].verdict.checked_at_millis,
            20_000
        );
    }

    #[test]
    fn shutdown_reports_worker_panic_without_payload_or_credentials() {
        let mut state = enabled();
        let diagnostics = DiagnosticsStore::new(2);
        let (entered, panicking) = mpsc::channel();
        state
            .schedule(FILE, identity(), 1, fake_hash, move |_| {
                move |_: &str| {
                    entered.send(()).unwrap();
                    panic!("private-payload");
                }
            })
            .unwrap();
        panicking.recv_timeout(WAIT).unwrap();
        state.stop().unwrap().discard(Some(&diagnostics));
        let events = diagnostics.recent(2);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].message, "Binary reputation worker panicked.");
        assert!(events[0].fields.is_empty());
    }
}
