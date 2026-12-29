//! One opt-in task per engine. Only the adapter publishes results. A worker
//! never owns adapter state, and cannot acquire the API key after revocation.
use std::{
    collections::HashMap,
    sync::Arc,
    thread::{self, JoinHandle},
};

use aetower_diagnostics::{
    DiagnosticsEvent, DiagnosticsLevel, DiagnosticsStore, DiagnosticsSubsystem,
};
use aetower_model::{BinaryReputation, EntitySnapshot};
use aetower_reputation::{RateLimiter, ReputationOutcome, VtClient, hash_file, permalink_for};

use super::entity_is_reputation_candidate;

#[derive(Default)]
pub(super) struct Reputation {
    running: bool,
    api_key: Option<String>,
    last_request_millis: u64,
    cache: HashMap<String, BinaryReputation>,
    pending: Option<Lookup>,
}

pub(super) struct Lookup {
    // Each job gets a fresh allocation, even after re-enabling the same key.
    consent: Option<Arc<str>>,
    worker: JoinHandle<Option<Response>>,
}

struct Response {
    path: String,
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
        self.cache.clear();
        if let Some(task) = &mut self.pending {
            task.consent = None;
        }
    }

    pub(super) fn enrich(
        &mut self,
        entities: &mut [EntitySnapshot],
        diagnostics: Option<&DiagnosticsStore>,
        now: u64,
    ) {
        if self
            .pending
            .as_ref()
            .is_some_and(|job| job.worker.is_finished())
        {
            self.collect(diagnostics);
        }
        if !self.running || self.api_key.is_none() {
            return;
        }

        let mut candidate = None;
        for entity in entities
            .iter_mut()
            .filter(|e| entity_is_reputation_candidate(e))
        {
            let Some(path) = &entity.executable_path else {
                continue;
            };
            if let Some(verdict) = self.cache.get(path) {
                entity.binary_reputation = Some(verdict.clone());
            } else if candidate.is_none() {
                candidate = Some(path);
            }
        }
        if let Some(path) = candidate
            && self
                .schedule(path, now, hash_file, move |key| {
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
        let worker = thread::Builder::new()
            .name("binary-reputation".into())
            .spawn(move || {
                permission.upgrade()?;
                let sha256 = hash(&path)?;
                let request = prepare(permission.upgrade()?.to_string());
                permission.upgrade()?;
                let outcome = request(&sha256);
                permission.upgrade()?;
                Some(Response {
                    path,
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

    fn collect(&mut self, diagnostics: Option<&DiagnosticsStore>) {
        let Some(job) = self.pending.take() else {
            return;
        };
        let Some(response) = job.join(diagnostics) else {
            return;
        };
        let Response {
            path,
            sha256,
            now,
            outcome,
        } = response;
        let verdict = match outcome {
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
                verdict
            }
            ReputationOutcome::Unknown => BinaryReputation {
                permalink: permalink_for(&sha256),
                sha256,
                checked_at_millis: now,
                ..Default::default()
            },
            ReputationOutcome::RateLimited | ReputationOutcome::Error(_) => return,
        };
        self.cache.insert(path, verdict);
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
    use std::{sync::mpsc, time::Duration};

    const WAIT: Duration = Duration::from_secs(5);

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
            .schedule("path", now, fake_hash, |_| {
                |_: &str| ReputationOutcome::Unknown
            })
            .unwrap();
    }

    #[test]
    fn opt_out_during_hash_prevents_request_even_after_reenable() {
        let mut state = enabled();
        let (entered, hashing) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        let (sent, requests) = mpsc::channel();
        state
            .schedule(
                "path",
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
        state.collect(None);
        assert!(requests.try_recv().is_err());
        assert!(state.cache.is_empty());
    }

    #[test]
    fn rekey_before_publication_discards_reply_and_cached_verdicts() {
        let mut state = enabled();
        let diagnostics = DiagnosticsStore::new(4);
        schedule_unknown(&mut state, 1);
        state.collect(None);
        assert_eq!(state.cache["path"].sha256, "digest");
        state.configure(true, " first ");
        assert_eq!(state.cache.len(), 1);
        schedule_unknown(&mut state, 2);
        assert!(state.pending.is_none());
        state
            .schedule("other", 20_000, fake_hash, |_| {
                |_: &str| ReputationOutcome::Found(BinaryReputation::default())
            })
            .unwrap();
        let start = std::time::Instant::now();
        while !state.pending.as_ref().unwrap().worker.is_finished() {
            assert!(start.elapsed() < WAIT);
            thread::yield_now();
        }
        state.configure(true, "second");
        state.collect(Some(&diagnostics));
        assert!(diagnostics.recent(4).is_empty());
        assert!(state.cache.is_empty());
    }

    #[test]
    fn stop_invalidates_in_flight_response_and_denies_new_jobs_until_restart() {
        let mut state = enabled();
        let (entered, requesting) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        state
            .schedule("path", 1, fake_hash, move |_| {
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
        state.collect(None);
        assert_eq!(state.cache["path"].checked_at_millis, 20_000);
    }

    #[test]
    fn shutdown_reports_worker_panic_without_payload_or_credentials() {
        let mut state = enabled();
        let diagnostics = DiagnosticsStore::new(2);
        let (entered, panicking) = mpsc::channel();
        state
            .schedule("private-path", 1, fake_hash, move |_| {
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
