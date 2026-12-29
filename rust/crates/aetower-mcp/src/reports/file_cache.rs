//! Share expensive reads for the same file version. No I/O under the map lock.
use std::{
    collections::HashMap,
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, OnceLock},
    time::{Duration, Instant},
};

const CAPACITY: usize = 128;
const MAX_AGE: Duration = Duration::from_secs(60);

#[derive(PartialEq, Eq, Clone, Copy)]
struct Version {
    device: u64,
    inode: u64,
    length: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl Version {
    fn read(path: &Path) -> Option<Self> {
        let stat = fs::metadata(path).ok()?;
        Some(Self {
            device: stat.dev(),
            inode: stat.ino(),
            length: stat.len(),
            modified: (stat.mtime(), stat.mtime_nsec()),
            changed: (stat.ctime(), stat.ctime_nsec()),
        })
    }
}

type Slot<V> = Arc<OnceLock<Option<Arc<V>>>>;

struct Entry<V> {
    version: Version,
    created: Instant,
    used: Instant,
    slot: Slot<V>,
}

pub(super) struct FileCache<V>(Mutex<HashMap<PathBuf, Entry<V>>>);

impl<V> Default for FileCache<V> {
    fn default() -> Self {
        Self(Mutex::default())
    }
}

impl<V> FileCache<V> {
    fn entries(&self) -> MutexGuard<'_, HashMap<PathBuf, Entry<V>>> {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn reserve(&self, path: &Path, version: Version, now: Instant) -> Slot<V> {
        let mut entries = self.entries();
        if let Some(entry) = entries.get_mut(path) {
            if entry.version == version
                && (entry.slot.get().is_none()
                    || now.saturating_duration_since(entry.created) < MAX_AGE)
            {
                entry.used = now;
                return entry.slot.clone();
            }
            entries.remove(path);
        }
        if entries.len() >= CAPACITY {
            let victim = entries
                .iter()
                .filter(|(_, entry)| entry.slot.get().is_some())
                .min_by_key(|(_, entry)| entry.used)
                .map(|(key, _)| key.clone());
            // During a burst of distinct in-flight reads retain no extra slots.
            let Some(victim) = victim else {
                return Slot::default();
            };
            entries.remove(&victim);
        }
        let slot = Slot::default();
        entries.insert(
            path.to_owned(),
            Entry {
                version,
                created: now,
                used: now,
                slot: slot.clone(),
            },
        );
        slot
    }

    pub(super) fn read(
        &self,
        path: &Path,
        load: impl FnOnce() -> Option<V>,
        retain: impl FnOnce(&V, u64) -> bool,
    ) -> Option<Arc<V>> {
        let version = Version::read(path)?;
        let slot = self.reserve(path, version, Instant::now());
        let value = slot.get_or_init(|| load().map(Arc::new)).clone();
        let stable = Version::read(path) == Some(version);
        if !stable || !value.as_deref().is_some_and(|v| retain(v, version.length)) {
            // A newer reader may already own the same path. Do not remove it.
            let mut entries = self.entries();
            if entries
                .get(path)
                .is_some_and(|e| Arc::ptr_eq(&e.slot, &slot))
            {
                entries.remove(path);
            }
        }
        if stable { value } else { None }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io,
        sync::atomic::{AtomicUsize, Ordering},
        thread,
    };

    #[test]
    fn concurrent_reads_share_one_slot_and_validate_replacement() -> io::Result<()> {
        let path = std::env::temp_dir().join(format!("aetower-cache-{}", std::process::id()));
        fs::create_dir(&path)?;
        let file = path.join("data");
        fs::write(&file, "old")?;
        let cache = FileCache::default();
        let calls = AtomicUsize::new(0);
        let read = || {
            cache.read(
                &file,
                || {
                    calls.fetch_add(1, Ordering::Relaxed);
                    fs::read_to_string(&file).ok()
                },
                |_, _| true,
            )
        };
        thread::scope(|scope| {
            let callers = (0..10).map(|_| scope.spawn(read)).collect::<Vec<_>>();
            for caller in callers {
                assert_eq!(
                    caller
                        .join()
                        .expect("reader")
                        .as_deref()
                        .map(String::as_str),
                    Some("old")
                );
            }
        });
        assert_eq!(calls.load(Ordering::Relaxed), 1);
        let swap = path.join("next");
        fs::write(&swap, "new")?;
        fs::rename(&swap, &file)?;
        assert_eq!(read().as_deref().map(String::as_str), Some("new"));
        fs::remove_file(&file)?;
        assert!(read().is_none());
        assert_eq!(calls.load(Ordering::Relaxed), 2);
        fs::remove_dir(path)
    }

    #[test]
    fn missing_invalid_and_unstable_inputs_do_not_fill_slots() -> io::Result<()> {
        let cache = FileCache::<u8>::default();
        let root = std::env::temp_dir().join(format!("aetower-failed-load-{}", std::process::id()));
        fs::create_dir(&root)?;
        for index in 0..1000 {
            assert!(
                cache
                    .read(
                        &root.join(index.to_string()),
                        || panic!("missing"),
                        |_, _| true
                    )
                    .is_none()
            );
        }
        let path = root.join("rules");
        fs::write(&path, "x")?;
        assert!(cache.read(&path, || None, |_, _| true).is_none());
        assert_eq!(
            cache.read(&path, || Some(3), |_, _| false).as_deref(),
            Some(&3)
        );
        assert!(
            cache
                .read(
                    &path,
                    || {
                        fs::write(&path, "changed").expect("fixture");
                        Some(4)
                    },
                    |_, _| true
                )
                .is_none()
        );
        assert!(cache.entries().is_empty());
        fs::remove_file(path)?;
        fs::remove_dir(root)
    }

    #[test]
    fn fixed_capacity_and_absolute_expiration() {
        let cache = FileCache::default();
        let version = Version::read(Path::new(".")).expect("working directory");
        let now = Instant::now();
        for index in 0..=CAPACITY {
            cache
                .reserve(
                    Path::new(&index.to_string()),
                    version,
                    now + Duration::from_millis(index as u64),
                )
                .set(Some(Arc::new(index)))
                .expect("fresh");
        }
        assert_eq!(cache.entries().len(), CAPACITY);
        assert!(!cache.entries().contains_key(Path::new("0")));
        let created = now + Duration::from_millis(1);
        assert!(
            cache
                .reserve(Path::new("1"), version, created + MAX_AGE / 2)
                .get()
                .is_some()
        );
        assert!(
            cache
                .reserve(Path::new("1"), version, created + MAX_AGE)
                .get()
                .is_none()
        );
    }
}
