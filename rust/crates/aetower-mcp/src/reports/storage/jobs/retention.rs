use super::*;
use std::collections::VecDeque;

const MAX_RESULTS: usize = 32;
const MAX_RESULT_BYTES: usize = 64 * 1024 * 1024;
const MAX_AGE: Duration = Duration::from_millis(STORAGE_SCAN_STATE_MAX_AGE_MILLIS);

struct Finished {
    retired: Instant,
    bytes: usize,
    job: Arc<StorageScanJob>,
}

#[derive(Default)]
pub(super) struct JobRegistry {
    pub(super) active: BTreeMap<String, Arc<StorageScanJob>>,
    pub(super) workers: BTreeMap<String, JoinHandle<()>>,
    finished: VecDeque<Finished>,
    bytes: usize,
}

impl JobRegistry {
    pub(super) fn insert(&mut self, job: Arc<StorageScanJob>) {
        self.active.insert(job.id.clone(), job);
    }

    pub(super) fn get(&self, id: &str) -> Option<&Arc<StorageScanJob>> {
        self.active.get(id).or_else(|| {
            self.finished
                .iter()
                .rev()
                .find(|entry| entry.job.id == id)
                .map(|entry| &entry.job)
        })
    }

    fn finish(&mut self, id: &str, bytes: usize, now: Instant) {
        // Cancellation and the worker exit can race. Whichever arrives second
        // must not refresh the lifetime or resurrect an already evicted result.
        if let Some(job) = self.active.remove(id) {
            self.bytes = self.bytes.saturating_add(bytes);
            self.finished.push_back(Finished {
                retired: now,
                bytes,
                job,
            });
        }
    }

    fn trim(&mut self, now: Instant) -> Vec<Arc<StorageScanJob>> {
        let mut retired = Vec::new();
        // Keep the latest result individually readable even if it is larger
        // than the aggregate budget. Age still applies to that final entry.
        while let Some(head) = self.finished.front() {
            if self.finished.len() <= MAX_RESULTS
                && (self.bytes <= MAX_RESULT_BYTES || self.finished.len() == 1)
                && now.saturating_duration_since(head.retired) < MAX_AGE
            {
                break;
            }
            if let Some(entry) = self.finished.pop_front() {
                self.bytes -= entry.bytes;
                retired.push(entry.job);
            }
        }
        retired
    }
}

impl StorageScanJobManager {
    pub(super) fn retire(&self, job: &StorageScanJob) {
        let bytes = {
            let state = lock_or_recover(&job.state);
            if state.status.is_active() {
                return;
            }
            state.result_json.as_ref().map_or(0, String::capacity)
        };
        let retired = {
            let mut registry = lock_or_recover(&self.jobs);
            let now = Instant::now();
            registry.finish(&job.id, bytes, now);
            registry.trim(now)
        };
        drop(retired);
    }

    pub(super) fn expire_finished(&self) {
        let (retired, workers) = {
            let mut registry = lock_or_recover(&self.jobs);
            let retired = registry.trim(Instant::now());
            let workers = registry
                .workers
                .extract_if(.., |_, handle| handle.is_finished())
                .collect::<Vec<_>>();
            (retired, workers)
        };
        // Never join, release a large report or persist a failure under the
        // reservation lock. Live workers keep their own job references.
        drop(retired);
        for (id, worker) in workers {
            if worker.join().is_err() {
                let active = lock_or_recover(&self.jobs).active.get(&id).cloned();
                if let Some(job) = active {
                    job.apply(ScanEvent::Fail("storage scan job panicked".to_owned()));
                    self.retire(&job);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn register(manager: &StorageScanJobManager, n: usize) -> Arc<StorageScanJob> {
        let request = StorageScanJobRequest::new(
            vec![format!("/fixture/{n}")],
            1,
            1,
            "fast_changed_only",
            "normal",
            Vec::new(),
        );
        let job = StorageScanJob::new(n.to_string(), request, None);
        assert!(manager.reserve_or_existing(&job).is_none());
        job
    }

    fn complete(job: &StorageScanJob) {
        assert!(job.apply_with(ScanEvent::Work("scan"), |_| Ok(1)));
        assert!(job.apply_with(ScanEvent::Finish(job.id.clone()), |_| Ok(2)));
    }

    #[test]
    fn bounded_results_preserve_readers_and_never_resurrect() {
        let manager = StorageScanJobManager::new();
        let held = register(&manager, 0);
        complete(&held);
        manager.retire(&held);
        for n in 1..=MAX_RESULTS {
            let job = register(&manager, n);
            complete(&job);
            manager.retire(&job);
        }
        manager.retire(&held);
        assert_eq!(lock_or_recover(&manager.jobs).finished.len(), MAX_RESULTS);
        assert!(manager.status("0").is_none());
        assert_eq!(
            manager.result("0"),
            Err("storage scan job not found: 0".into())
        );
        assert!(held.response(false).result_available);
        let id = MAX_RESULTS.to_string();
        assert_eq!(manager.result(&id), Ok(id.clone()));
    }

    #[test]
    fn byte_and_time_limits_preserve_live_jobs_and_latest_result() {
        use StorageScanJobStatusKind::*;
        let manager = StorageScanJobManager::new();
        for (n, status) in [Queued, Running, PausedQueued, Paused]
            .into_iter()
            .enumerate()
        {
            let job = register(&manager, n);
            lock_or_recover(&job.state).status = status;
            manager.retire(&job);
        }
        let one = register(&manager, 10);
        let two = register(&manager, 11);
        complete(&one);
        complete(&two);
        let mut registry = lock_or_recover(&manager.jobs);
        let now = Instant::now();
        registry.finish(&one.id, MAX_RESULT_BYTES, now);
        registry.finish(&two.id, MAX_RESULT_BYTES + 1, now);
        assert_eq!(registry.trim(now).len(), 1);
        assert!(registry.get(&one.id).is_none());
        assert!(registry.get(&two.id).is_some());
        assert!(
            registry
                .trim(now + MAX_AGE - Duration::from_millis(1))
                .is_empty()
        );
        assert_eq!(registry.trim(now + MAX_AGE).len(), 1);
        assert_eq!(registry.bytes, 0);
        assert_eq!(registry.active.len(), 4);
    }

    #[test]
    fn worker_completion_is_reaped_without_waiting_for_a_live_worker() {
        let manager = StorageScanJobManager::new();
        let (sender, receiver) = std::sync::mpsc::channel::<()>();
        let worker = thread::spawn(move || {
            receiver
                .recv_timeout(Duration::from_secs(5))
                .expect("released");
        });
        lock_or_recover(&manager.jobs)
            .workers
            .insert("worker".into(), worker);
        manager.expire_finished();
        assert_eq!(lock_or_recover(&manager.jobs).workers.len(), 1);
        sender.send(()).expect("live");
        let deadline = Instant::now() + Duration::from_secs(5);
        while !lock_or_recover(&manager.jobs).workers.is_empty() {
            assert!(Instant::now() < deadline);
            manager.expire_finished();
            thread::yield_now();
        }
    }
}
