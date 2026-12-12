use parking_lot::Mutex;
use std::{
    collections::HashMap,
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};

const CAPACITY: usize = 512;
const HIT_TTL: Duration = Duration::from_secs(300);
const MISS_TTL: Duration = Duration::from_secs(30);

#[derive(Debug)]
struct Entry {
    created: Instant,
    last_used: Instant,
    value: Arc<OnceLock<Option<String>>>,
}

#[derive(Default, Debug)]
pub(super) struct VersionCache(Mutex<HashMap<String, Entry>>);

impl VersionCache {
    pub(super) fn resolve(
        &self,
        path: &str,
        load: impl FnOnce() -> Option<String>,
    ) -> Option<String> {
        self.slot(path, Instant::now()).get_or_init(load).clone()
    }

    // Only the slot lookup holds the map lock. Unrelated bundle reads run
    // independently and all callers of the same slot share its initialization.
    fn slot(&self, path: &str, now: Instant) -> Arc<OnceLock<Option<String>>> {
        let mut entries = self.0.lock();
        if let Some(entry) = entries.get_mut(path) {
            let ttl = match entry.value.get() {
                None => return Arc::clone(&entry.value),
                Some(None) => MISS_TTL,
                Some(Some(_)) => HIT_TTL,
            };
            if now.saturating_duration_since(entry.created) < ttl {
                entry.last_used = now;
                return Arc::clone(&entry.value);
            }
            entries.remove(path);
        }
        if entries.len() >= CAPACITY {
            let oldest = entries
                .iter()
                .filter(|(_, entry)| entry.value.get().is_some())
                .min_by_key(|(_, entry)| entry.last_used)
                .map(|(key, _)| key.clone());
            // If all slots are busy, serve this request without retaining it.
            let Some(oldest) = oldest else {
                return Arc::default();
            };
            entries.remove(&oldest);
        }
        let value = Arc::default();
        entries.insert(
            path.to_owned(),
            Entry {
                created: now,
                last_used: now,
                value: Arc::clone(&value),
            },
        );
        value
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn refreshes_hits_and_misses_at_separate_deadlines() {
        let cache = VersionCache::default();
        let now = Instant::now();
        cache.slot("hit", now).get_or_init(|| Some("1".into()));
        cache.slot("miss", now).get_or_init(|| None);
        assert!(cache.slot("hit", now + MISS_TTL).get().is_some());
        assert!(cache.slot("miss", now + MISS_TTL).get().is_none());
        assert!(cache.slot("hit", now + HIT_TTL).get().is_none());
    }

    #[test]
    fn shares_reads_and_bounds_retention() {
        let cache = VersionCache::default();
        let reads = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..10 {
                scope.spawn(|| {
                    let result = cache.resolve("bundle", || {
                        reads.fetch_add(1, Ordering::Relaxed);
                        Some("1".into())
                    });
                    assert_eq!(result.as_deref(), Some("1"));
                });
            }
        });
        assert_eq!(reads.load(Ordering::Relaxed), 1);
        for id in 0..CAPACITY {
            cache.resolve(&id.to_string(), || None);
        }
        assert_eq!(cache.0.lock().len(), CAPACITY);
        assert!(!cache.0.lock().contains_key("bundle"));
    }
}
