//! Share the expensive, limit-independent part of concurrent index reads.

use super::{IndexReportSections, StorageVolumeState, lock_or_recover};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock, Weak},
    time::{Duration, Instant},
};

const SECTIONS_TTL: Duration = Duration::from_secs(30);

/// Exactly the live inputs consumed by StorageSizeIndex::load_volume_forecasts.
/// Mount order and repeated paths matter to the SQL aggregation.
#[derive(PartialEq, Eq)]
struct ForecastInput {
    path: String,
    free: u64,
    available: u64,
    purgeable: u64,
    important: Option<u64>,
    opportunistic: Option<u64>,
}

#[derive(PartialEq, Eq)]
pub(super) struct Key {
    dirty_stamp: u64,
    generation: (u64, u64),
    roots: Vec<String>,
    repository_fingerprints: Vec<(String, String)>,
    volumes: Vec<ForecastInput>,
}

impl Key {
    pub(super) fn new(
        dirty_stamp: u64,
        generation: (u64, u64),
        roots: &[PathBuf],
        repository_fingerprints: Vec<(String, String)>,
        volumes: &[StorageVolumeState],
    ) -> Self {
        Self {
            dirty_stamp,
            generation,
            // Match the exact strings used by the SQL root predicates.
            roots: roots
                .iter()
                .map(|root| root.display().to_string())
                .collect(),
            repository_fingerprints,
            volumes: volumes
                .iter()
                .map(|volume| ForecastInput {
                    path: volume.path.clone(),
                    free: volume.free_now_bytes,
                    available: volume.available_bytes,
                    purgeable: volume.purgeable_bytes_estimate,
                    important: volume.important_usage_available_bytes,
                    opportunistic: volume.opportunistic_usage_available_bytes,
                })
                .collect(),
        }
    }
}

struct Slot {
    key: Key,
    started: Instant,
    as_of_millis: u64,
    sections: OnceLock<IndexReportSections>,
}

#[derive(Default)]
struct Slots {
    current: Option<Arc<Slot>>,
    // Let A, B, A callers share an unfinished A without retaining two reports.
    pending: Vec<Weak<Slot>>,
}

#[derive(Default)]
pub(super) struct Memo(Mutex<Slots>);

impl Memo {
    pub(super) fn resolve(
        &self,
        key: Key,
        now: Instant,
        as_of_millis: u64,
        compute: impl FnOnce() -> IndexReportSections,
    ) -> (IndexReportSections, bool) {
        let slot = self.slot(key, now, as_of_millis);
        let mut hit = true;
        // SQL, Git, waiting for a matching read and cloning the result all run
        // outside the slot mutex. A late initializer cannot replace a newer key.
        let sections = slot.sections.get_or_init(|| {
            hit = false;
            compute()
        });
        (sections.clone(), hit)
    }

    fn slot(&self, key: Key, now: Instant, as_of_millis: u64) -> Arc<Slot> {
        let matches = |slot: &Slot| {
            slot.key == key
                && now.saturating_duration_since(slot.started) < SECTIONS_TTL
                && Duration::from_millis(as_of_millis.abs_diff(slot.as_of_millis)) < SECTIONS_TTL
        };
        let mut slots = lock_or_recover(&self.0);
        if let Some(slot) = &slots.current
            && matches(slot)
        {
            return Arc::clone(slot);
        }
        slots.pending.retain(|weak| weak.strong_count() > 0);
        if let Some(slot) = slots
            .pending
            .iter()
            .filter_map(Weak::upgrade)
            .find(|slot| slot.sections.get().is_none() && matches(slot))
        {
            return slot;
        }
        let slot = Arc::new(Slot {
            key,
            started: now,
            as_of_millis,
            sections: OnceLock::new(),
        });
        let previous = slots.current.replace(Arc::clone(&slot));
        if let Some(old) = &previous
            && old.sections.get().is_none()
        {
            slots.pending.push(Arc::downgrade(old));
        }
        drop(slots);
        slot
    }
}

#[cfg(test)]
mod tests;
