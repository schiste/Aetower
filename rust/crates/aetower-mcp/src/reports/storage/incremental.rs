#[cfg(test)]
use super::state_store::StorageMeasurementJob;
use super::*;

#[cfg(not(test))]
const STORAGE_MEASUREMENT_LEASE_MILLIS: u64 = 30_000;
#[cfg(not(test))]
const STORAGE_BACKGROUND_WORKER_POLL: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug)]
pub(super) struct StorageIncrementalDrainPolicy {
    dirty_batch_limit: usize,
    per_subtree_budget: Duration,
    report_item_limit: usize,
    worker_round_limit: usize,
    idle_round_limit: usize,
    continuation_delay: Duration,
    round_budget_error: &'static str,
}

impl StorageIncrementalDrainPolicy {
    pub(super) fn background_launch() -> Self {
        Self {
            dirty_batch_limit: 2,
            per_subtree_budget: Duration::from_millis(220),
            report_item_limit: 24,
            worker_round_limit: 1,
            idle_round_limit: 1,
            continuation_delay: Duration::from_millis(1_500),
            round_budget_error: "incremental_background_round_budget_exhausted",
        }
    }

    #[cfg(test)]
    fn full_drain() -> Self {
        Self {
            dirty_batch_limit: 8,
            per_subtree_budget: Duration::from_millis(900),
            report_item_limit: 40,
            worker_round_limit: 64,
            idle_round_limit: 2,
            continuation_delay: Duration::from_millis(500),
            round_budget_error: "incremental_worker_round_budget_exhausted",
        }
    }
}

pub(super) fn ensure_dirty_storage_subtree_measurement(
    roots: &[PathBuf],
    dirty_summary: &StorageDirtyPathSummary,
) {
    if dirty_summary.dirty_path_count == 0 {
        return;
    }
    let storage_index = StorageSizeIndex::open();
    let queued_paths = storage_index.load_dirty_path_strings(roots, 512);
    let now_millis = storage_now_millis();
    let result = StorageIncrementalMeasurementResult {
        started_at_millis: now_millis,
        dirty_paths: queued_paths,
        partial: true,
        continuation_pending: true,
        last_error: Some("durable_measurement_queued".to_owned()),
        ..StorageIncrementalMeasurementResult::default()
    };
    storage_index.record_incremental_measurement_job(roots, &[], &result, now_millis);
}

use std::sync::atomic::AtomicBool;

struct Worker {
    stop: Arc<AtomicBool>,
    handle: JoinHandle<()>,
}

struct WorkerPool {
    worker: Option<Worker>,
    owners: usize,
}

impl WorkerPool {
    const fn new() -> Self {
        Self {
            worker: None,
            owners: 0,
        }
    }

    fn join(&mut self) {
        if let Some(worker) = self.worker.take() {
            worker.stop.store(true, AtomicOrdering::Release);
            worker.handle.thread().unpark();
            if worker.handle.join().is_err() {
                eprintln!("aetower-mcp: storage worker panicked");
            }
        }
    }
}

struct WorkerLease<'a>(&'a Mutex<WorkerPool>);

impl Drop for WorkerLease<'_> {
    fn drop(&mut self) {
        // Only listeners lock the pool. Finish a claimed job before handing the
        // worker to another listener, without opening a second claim window.
        let mut pool = lock_or_recover(self.0);
        pool.owners -= 1;
        if pool.owners == 0 {
            pool.join();
        }
    }
}

fn acquire_worker(
    pool: &Mutex<WorkerPool>,
    run: impl FnOnce(Arc<AtomicBool>) + Send + 'static,
) -> WorkerLease<'_> {
    let mut state = lock_or_recover(pool);
    state.owners += 1;
    if state
        .worker
        .as_ref()
        .is_some_and(|worker| worker.handle.is_finished())
    {
        state.join();
        eprintln!("aetower-mcp: storage worker exited unexpectedly, restarting");
    }
    if state.worker.is_none() {
        let stop = Arc::new(AtomicBool::new(false));
        let signal = Arc::clone(&stop);
        match thread::Builder::new()
            .name("aetower-storage-worker".to_owned())
            .spawn(move || run(signal))
        {
            Ok(handle) => state.worker = Some(Worker { stop, handle }),
            Err(error) => eprintln!("aetower-mcp: storage worker spawn failed: {error}"),
        }
    }
    WorkerLease(pool)
}

#[cfg(not(test))]
pub(crate) fn start_storage_background_services() -> impl Drop {
    static POOL: Mutex<WorkerPool> = Mutex::new(WorkerPool::new());
    acquire_worker(&POOL, storage_background_worker_loop)
}

#[cfg(not(test))]
fn storage_background_worker_loop(stop: Arc<AtomicBool>) {
    let mut claim_failed = false;
    while !stop.load(AtomicOrdering::Acquire) {
        let storage_index = StorageSizeIndex::open();
        let now_millis = storage_now_millis();
        let claim = storage_index
            .claim_next_storage_measurement_job(now_millis, STORAGE_MEASUREMENT_LEASE_MILLIS);
        if claim.is_err() && !claim_failed {
            eprintln!("aetower-mcp: storage job claim failed, retrying after poll interval");
        }
        claim_failed = claim.is_err();
        if let Ok(Some(job)) = claim {
            if run_claimed_storage_measurement_job(&storage_index, job).is_err() {
                eprintln!(
                    "aetower-mcp: storage job completion write failed, retry after lease expiry"
                );
            }
        } else {
            drop(storage_index);
            thread::park_timeout(STORAGE_BACKGROUND_WORKER_POLL);
        }
    }
}

pub(super) fn run_claimed_storage_measurement_job(
    storage_index: &StorageSizeIndex,
    job: StorageMeasurementJob,
) -> Result<(), String> {
    let result = match job.job_kind.as_str() {
        "dirty_subtree_incremental" => {
            let result = drain_dirty_storage_subtrees(
                storage_index,
                &job.roots,
                StorageIncrementalDrainPolicy::background_launch(),
            );
            return storage_index.finish_incremental_measurement_job(
                &job,
                &result,
                storage_now_millis(),
            );
        }
        "legacy_file_index_backfill" => storage_index
            .indexed_source_roots()
            .and_then(|roots| {
                storage_index.refresh_materialized_storage_for_source_roots_checked(&roots)
            })
            .map(|_| ()),
        _ => Err(format!("unsupported_measurement_job_kind:{}", job.job_kind)),
    };
    storage_index.finish_storage_measurement_job(
        &job,
        result.is_ok(),
        result.err().as_deref(),
        storage_now_millis(),
    )
}

#[cfg(test)]
pub(super) fn run_dirty_storage_subtree_measurement_worker(
    storage_index: &StorageSizeIndex,
    roots: &[PathBuf],
) {
    run_dirty_storage_subtree_measurement_worker_with_policy(
        storage_index,
        roots,
        StorageIncrementalDrainPolicy::full_drain(),
    );
}

#[cfg(test)]
pub(super) fn run_dirty_storage_subtree_measurement_worker_with_policy(
    storage_index: &StorageSizeIndex,
    roots: &[PathBuf],
    policy: StorageIncrementalDrainPolicy,
) {
    let result = drain_dirty_storage_subtrees(storage_index, roots, policy);
    storage_index.record_incremental_measurement_job(roots, &[], &result, storage_now_millis());
}

fn drain_dirty_storage_subtrees(
    storage_index: &StorageSizeIndex,
    roots: &[PathBuf],
    policy: StorageIncrementalDrainPolicy,
) -> StorageIncrementalMeasurementResult {
    let mut idle_rounds = 0usize;
    let mut rounds = 0;
    loop {
        rounds += 1;
        let mut result =
            measure_dirty_storage_subtrees_once_with_policy(storage_index, roots, policy);
        let remaining_dirty = storage_index.dirty_path_summary(roots, 1).dirty_path_count;
        if remaining_dirty == 0 {
            return result;
        }
        if result.measured_path_count == 0 && result.measured_file_count == 0 {
            idle_rounds = idle_rounds.saturating_add(1);
            if idle_rounds >= policy.idle_round_limit && !result.partial {
                return result;
            }
        } else {
            idle_rounds = 0;
        }
        if rounds >= policy.worker_round_limit {
            result.partial = true;
            result.continuation_pending = true;
            result.last_error = Some(policy.round_budget_error.to_owned());
            return result;
        }
        thread::sleep(policy.continuation_delay);
    }
}

#[cfg(test)]
pub(super) fn measure_dirty_storage_subtrees_once(
    storage_index: &StorageSizeIndex,
    roots: &[PathBuf],
) -> StorageIncrementalMeasurementResult {
    let result = measure_dirty_storage_subtrees_once_with_policy(
        storage_index,
        roots,
        StorageIncrementalDrainPolicy::full_drain(),
    );
    storage_index.record_incremental_measurement_job(roots, &[], &result, storage_now_millis());
    result
}

pub(super) fn measure_dirty_storage_subtrees_once_with_policy(
    storage_index: &StorageSizeIndex,
    roots: &[PathBuf],
    policy: StorageIncrementalDrainPolicy,
) -> StorageIncrementalMeasurementResult {
    let started_at_millis = storage_now_millis();
    let dirty_cutoff = storage_index.dirty_revision();
    let dirty_records = storage_index.load_dirty_path_records(roots, policy.dirty_batch_limit);
    let dirty_paths = dirty_records
        .iter()
        .map(|record| record.path.clone())
        .collect::<Vec<_>>();
    let mut result = StorageIncrementalMeasurementResult {
        started_at_millis,
        dirty_paths,
        ..StorageIncrementalMeasurementResult::default()
    };
    if dirty_records.is_empty() {
        super::projection::persist_storage_situation_snapshot_for_index(
            storage_index,
            roots,
            "incremental_dirty_subtree_idle",
        );
        return result;
    }

    let mut metrics = StorageScanMetrics {
        storage_index_status: storage_index.status.clone(),
        ..StorageScanMetrics::default()
    };
    let mut affected_source_roots = BTreeSet::new();
    let mut completed_dirty_paths = Vec::new();
    let mut deferred_dirty_paths = Vec::new();
    for record in dirty_records {
        let path = PathBuf::from(&record.path);
        let source_root = storage_index.source_root_for_incremental_path(&path, roots);
        affected_source_roots.insert(source_root.display().to_string());

        let metadata = match fs::symlink_metadata(&path) {
            Ok(metadata) if !metadata.file_type().is_symlink() => metadata,
            Ok(_) | Err(_) => {
                match storage_index.remove_indexed_subtree_checked(
                    &path,
                    roots,
                    storage_now_millis(),
                ) {
                    Ok(source_roots) => {
                        affected_source_roots.extend(source_roots);
                        completed_dirty_paths.push(record.path);
                    }
                    Err(error) => {
                        result.partial = true;
                        result.continuation_pending = true;
                        result.last_error = Some(format!("remove_indexed_subtree:{error}"));
                        deferred_dirty_paths.push(record.path);
                    }
                }
                continue;
            }
        };
        if !metadata.is_dir() && !metadata.is_file() {
            match storage_index.remove_indexed_subtree_checked(&path, roots, storage_now_millis()) {
                Ok(source_roots) => {
                    affected_source_roots.extend(source_roots);
                    completed_dirty_paths.push(record.path);
                }
                Err(error) => {
                    result.partial = true;
                    result.continuation_pending = true;
                    result.last_error = Some(format!("remove_indexed_subtree:{error}"));
                    deferred_dirty_paths.push(record.path);
                }
            }
            continue;
        }

        let mut collector = StorageCandidateCollector::new(policy.report_item_limit);
        let options = StorageHygieneOptions {
            max_depth: 12,
            limit: policy.report_item_limit,
            mode: StorageScanMode::FastChangedOnly,
            runtime: None,
            dirty_paths: Vec::new(),
        };
        let deadline = Instant::now() + policy.per_subtree_budget;
        let scan_result = scan_root_with_source_root(
            &path,
            &source_root,
            &options,
            deadline,
            storage_now_millis(),
            storage_index,
            &mut collector,
            &mut metrics,
        );
        result.measured_directory_count = result
            .measured_directory_count
            .saturating_add(scan_result.scanned_dirs);
        result.partial |= scan_result.walk_truncated || scan_result.sizing_truncated;
        if scan_result.walk_truncated || scan_result.sizing_truncated {
            result.continuation_pending = true;
            result.last_error = Some("incremental_subtree_budget_exhausted".to_owned());
            deferred_dirty_paths.push(record.path);
        } else {
            completed_dirty_paths.push(record.path);
        }
    }

    if let Err(error) = storage_index.flush_pending_rows_checked() {
        result.partial = true;
        result.continuation_pending = true;
        result.last_error = Some(format!("flush_incremental_measurements:{error}"));
    } else if let Err(error) =
        storage_index.refresh_materialized_storage_for_source_roots_checked(&affected_source_roots)
    {
        result.partial = true;
        result.continuation_pending = true;
        result.last_error = Some(format!("refresh_incremental_materialized_index:{error}"));
    }
    if result.last_error.is_none()
        && !completed_dirty_paths.is_empty()
        && let Err(error) = storage_index.mark_dirty_paths_clean_checked(
            &completed_dirty_paths,
            storage_now_millis(),
            dirty_cutoff,
        )
    {
        result.partial = true;
        result.continuation_pending = true;
        result.last_error = Some(format!("mark_incremental_paths_clean:{error}"));
    }
    if !deferred_dirty_paths.is_empty()
        && let Err(error) = storage_index.mark_dirty_paths_deferred_checked(
            &deferred_dirty_paths,
            storage_now_millis(),
            dirty_cutoff,
        )
    {
        result.partial = true;
        result.continuation_pending = true;
        result.last_error = Some(format!("mark_incremental_paths_deferred:{error}"));
    }
    result.measured_path_count = metrics.storage_index_writes;
    result.measured_file_count = metrics.sized_entry_count;
    super::projection::persist_storage_situation_snapshot_for_index(
        storage_index,
        roots,
        "incremental_dirty_subtree",
    );
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn listener_leases_share_stop_join_and_restart_the_worker() {
        let pool = Mutex::new(WorkerPool::new());
        for _ in 0..3 {
            let (tx, rx) = std::sync::mpsc::channel();
            let lease = acquire_worker(&pool, move |stop| {
                tx.send("started").unwrap();
                while !stop.load(AtomicOrdering::Acquire) {
                    thread::park_timeout(Duration::from_secs(5));
                }
                tx.send("stopped").unwrap();
            });
            assert_eq!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), "started");
            let other = acquire_worker(&pool, |_| panic!("duplicate worker"));
            drop(lease);
            assert!(rx.try_recv().is_err());
            let before = Instant::now();
            drop(other);
            assert_eq!(rx.try_recv().unwrap(), "stopped");
            assert!(before.elapsed() < Duration::from_secs(2));
            assert!(lock_or_recover(&pool).worker.is_none());
        }
    }
}
