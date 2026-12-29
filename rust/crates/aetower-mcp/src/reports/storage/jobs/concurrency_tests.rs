use super::*;
use std::sync::Barrier;

const CALLERS: usize = 10;

fn simultaneous<T: Send>(submit: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let barrier = Barrier::new(CALLERS);
    let owner = state_store::TestIndex::current();
    thread::scope(|scope| {
        let workers = (0..CALLERS)
            .map(|index| {
                let submit = &submit;
                let barrier = &barrier;
                let owner = &owner;
                scope.spawn(move || {
                    let _scope = owner.enter();
                    barrier.wait();
                    submit(index)
                })
            })
            .collect::<Vec<_>>();
        workers
            .into_iter()
            .map(|worker| match worker.join() {
                Ok(result) => result,
                Err(error) => std::panic::resume_unwind(error),
            })
            .collect()
    })
}

#[test]
fn scan_reservation_rechecks_all_prepared_candidates() {
    let manager = StorageScanJobManager::new();
    let request = StorageScanJobRequest::new(
        vec!["scan-reservation".to_owned()],
        3,
        10,
        "fast_changed_only",
        "normal",
        Vec::new(),
    );
    // Every contender has missed the fast lookup before any may register.
    let candidates = (0..CALLERS)
        .map(|index| StorageScanJob::new(index.to_string(), request.clone(), None))
        .collect::<Vec<_>>();
    let results = simultaneous(|index| manager.reserve_or_existing(&candidates[index]));
    let jobs = lock_or_recover(&manager.jobs);
    assert_eq!(jobs.active.len(), 1);
    assert_eq!(results.iter().filter(|result| result.is_none()).count(), 1);
    for (index, existing) in results.iter().enumerate() {
        let job = existing.as_ref().unwrap_or(&candidates[index]);
        assert!(Arc::ptr_eq(&jobs.active[&job.id], job));
    }
}

struct HeldVolume(String);

impl Drop for HeldVolume {
    fn drop(&mut self) {
        storage_scan_jobs().release_volume_slot(&self.0);
    }
}

#[test]
fn scan_start_coalesces_ten_concurrent_requests_and_allows_restart() {
    let manager = storage_scan_jobs();
    let root = std::env::temp_dir().join(format!(
        "aetower-coalescing-{}-{}",
        std::process::id(),
        storage_now_millis()
    ));
    let roots = vec![root.display().to_string()];
    // The missing root gives this test a dedicated queue. Hold its slot so a
    // fast scan cannot finish between submissions, without sleeping or polling.
    let key = storage_scan_volume_key(&roots);
    assert!(key.starts_with("roots:"));
    assert!(lock_or_recover(&manager.active_volume_keys).insert(key.clone()));
    let _hold = HeldVolume(key);
    let start = || match storage_scan_start_json(
        roots.clone(),
        3,
        10,
        "fast_changed_only",
        "normal",
        Vec::new(),
    ) {
        Ok(json) => match serde_json::from_str::<serde_json::Value>(&json) {
            Ok(response) => response,
            Err(error) => panic!("decode scan start: {error}"),
        },
        Err(error) => panic!("start scan: {error}"),
    };
    let responses = simultaneous(|_| start());
    let Some(id) = responses[0]["job_id"].as_str() else {
        panic!("missing scan identifier");
    };
    assert!(responses.iter().all(|response| response["job_id"] == id));
    assert_eq!(
        responses.iter().filter(|r| r["coalesced"] == false).count(),
        1
    );
    assert_eq!(
        responses.iter().filter(|r| r["coalesced"] == true).count(),
        CALLERS - 1
    );
    let cancel_and_join = |id: &str| {
        let worker = lock_or_recover(&manager.jobs).workers.remove(id);
        assert!(
            manager
                .cancel(id)
                .is_some_and(|job| job.status == "cancelled")
        );
        assert!(manager.job(id).is_some());
        assert!(worker.is_some_and(|handle| handle.join().is_ok()));
    };
    cancel_and_join(id);
    let restarted = start();
    assert_eq!(restarted["coalesced"], false);
    let Some(next_id) = restarted["job_id"].as_str() else {
        panic!("missing restart identifier");
    };
    assert_ne!(next_id, id);
    cancel_and_join(next_id);
}
