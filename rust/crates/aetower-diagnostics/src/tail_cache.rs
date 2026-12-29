use crate::{DiagnosticsEvent, DiagnosticsField};
use std::{
    collections::VecDeque,
    fmt,
    fs::{self, File, Metadata},
    io::{BufRead, BufReader},
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};

const MAX_AGE: Duration = Duration::from_secs(5);
const MAX_ROWS: usize = 4_096;
const MAX_BYTES: usize = 4 * 1024 * 1024;

#[derive(Default)]
pub(super) struct TailCache {
    entry: Option<Entry>,
    #[cfg(test)]
    scans: usize,
}

// Keep persisted payloads out of DiagnosticsStore's debug representation.
impl fmt::Debug for TailCache {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TailCache").finish_non_exhaustive()
    }
}

struct Entry {
    stamp: Stamp,
    loaded: Instant,
    complete: bool,
    rows: Arc<VecDeque<DiagnosticsEvent>>,
}

impl TailCache {
    pub(super) fn invalidate(&mut self) {
        self.entry = None;
    }

    pub(super) fn read(
        &mut self,
        path: &Path,
        limit: usize,
        flushed: bool,
    ) -> Arc<VecDeque<DiagnosticsEvent>> {
        let Ok(file) = File::open(path) else {
            self.invalidate();
            return Arc::default();
        };
        let before = if flushed {
            file.metadata().ok().and_then(stamp)
        } else {
            None
        };
        if let Some(entry) = &self.entry
            && before == Some(entry.stamp)
            && entry.loaded.elapsed() < MAX_AGE
            && (entry.complete || entry.rows.len() >= limit)
        {
            return Arc::clone(&entry.rows);
        }

        self.invalidate();
        #[cfg(test)]
        {
            self.scans += 1;
        }
        let mut complete = true;
        let mut retained = VecDeque::new();
        for line in BufReader::new(&file).lines() {
            // Return the valid prefix as before, but retry on the next query.
            let Ok(line) = line else {
                return Arc::new(retained);
            };
            let Ok(mut event) = serde_json::from_str::<DiagnosticsEvent>(&line) else {
                continue;
            };
            event.redact_credentials();
            if retained.len() >= limit {
                retained.pop_front();
                complete = false;
            }
            retained.push_back(event);
        }

        let rows = Arc::new(retained);
        // A rename can change the path without changing the open descriptor.
        if let Some(original) = before
            && rows.len() <= MAX_ROWS
            && allocation_bytes(&rows) <= MAX_BYTES
            && file.metadata().ok().and_then(stamp) == before
            && fs::metadata(path).ok().and_then(stamp) == before
        {
            self.entry = Some(Entry {
                stamp: original,
                loaded: Instant::now(),
                complete,
                rows: Arc::clone(&rows),
            });
        }
        rows
    }
}

fn allocation_bytes(rows: &VecDeque<DiagnosticsEvent>) -> usize {
    let mut bytes = rows.capacity() * size_of::<DiagnosticsEvent>();
    for event in rows {
        bytes += event.id.capacity() + event.event_type.capacity() + event.message.capacity();
        bytes += event.entity_id.as_ref().map_or(0, String::capacity);
        bytes += event.adapter.as_ref().map_or(0, String::capacity);
        bytes += event.capability.as_ref().map_or(0, String::capacity);
        bytes += event.fields.capacity() * size_of::<DiagnosticsField>();
        for field in &event.fields {
            bytes += field.key.capacity() + field.value.capacity();
        }
    }
    bytes
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    device: u64,
    inode: u64,
    length: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

#[cfg(unix)]
fn stamp(meta: Metadata) -> Option<Stamp> {
    use std::os::unix::fs::MetadataExt;
    meta.is_file().then(|| Stamp {
        device: meta.dev(),
        inode: meta.ino(),
        length: meta.len(),
        modified: (meta.mtime(), meta.mtime_nsec()),
        changed: (meta.ctime(), meta.ctime_nsec()),
    })
}

#[cfg(not(unix))]
fn stamp(_: Metadata) -> Option<Stamp> {
    // Without a reliable identity, reopen and parse on every read.
    None
}

#[cfg(all(test, unix))]
mod tests;
