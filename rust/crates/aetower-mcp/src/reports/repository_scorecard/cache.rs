//! Share identical active scans. Only successful results survive on disk.
use super::{
    RepositoryScorecardReport, current_millis, result_cache_key, scorecard_cache_lookup_key,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const FRESH_MILLIS: u64 = 24 * 60 * 60 * 1000;
const HARD_MAX_MILLIS: u64 = 14 * FRESH_MILLIS;
const MAX_RECORDS: usize = 64;
const MAX_ACTIVE: usize = 64;
// Allow for duplicated check details in the normalized report (16 MiB input).
const MAX_RECORD_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Eq, Hash, PartialEq)]
struct RequestKey {
    dir: PathBuf,
    repo_root: String,
    remote_url: String,
    commit_sha: Option<String>,
    requested_mode: String,
    timeout: Duration,
    refresh: bool,
}

type Slot = Arc<OnceLock<Arc<RepositoryScorecardReport>>>;
static ACTIVE: LazyLock<Mutex<HashMap<Arc<RequestKey>, Slot>>> = LazyLock::new(Mutex::default);

struct Request {
    key: Arc<RequestKey>,
    slot: Slot,
}

impl Request {
    fn join(
        dir: &Path,
        base: &RepositoryScorecardReport,
        timeout: Duration,
        refresh: bool,
    ) -> Self {
        let key = Arc::new(RequestKey {
            dir: dir.to_owned(),
            repo_root: base.repo_root.clone(),
            remote_url: base.remote_url.clone(),
            commit_sha: base.commit_sha.clone(),
            requested_mode: base.requested_mode.clone(),
            timeout,
            refresh,
        });
        let mut active = ACTIVE.lock().unwrap_or_else(|err| err.into_inner());
        let slot = Self::reserve(&mut active, &key);
        Self { key, slot }
    }

    fn reserve(active: &mut HashMap<Arc<RequestKey>, Slot>, key: &Arc<RequestKey>) -> Slot {
        if let Some(slot) = active.get(key) {
            return slot.clone();
        }
        let slot = Slot::default();
        if active.len() < MAX_ACTIVE {
            active.insert(key.clone(), slot.clone());
        }
        slot
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        let mut active = ACTIVE.lock().unwrap_or_else(|err| err.into_inner());
        if active
            .get(&self.key)
            .is_some_and(|slot| Arc::ptr_eq(slot, &self.slot))
        {
            active.remove(&self.key);
        }
    }
}

pub(super) fn load_or_fetch(
    dir: &Path,
    mut base: RepositoryScorecardReport,
    timeout: Duration,
    refresh: bool,
    fetch: impl FnOnce(RepositoryScorecardReport) -> RepositoryScorecardReport,
) -> RepositoryScorecardReport {
    let request = Request::join(dir, &base, timeout, refresh);
    let report = request
        .slot
        .get_or_init(|| {
            let key = scorecard_cache_lookup_key(&base, &base.requested_mode);
            let path = dir.join(format!("{key}.json"));
            let observed = FileStamp::read(&path);
            if !refresh && let Some(hit) = read(&path, &base, current_millis()) {
                return Arc::new(hit);
            }
            base.cache_key = Some(key);
            base.cache_status = if refresh { "refresh" } else { "miss" }.to_owned();
            let mut report = fetch(base);
            if report.status == "ok" {
                let now = current_millis();
                report.cached_at_millis = Some(now);
                let previous = std::mem::replace(&mut report.cache_status, "saved".to_owned());
                match observed.and_then(|stamp| save(dir, &path, now, &report, stamp)) {
                    Ok(true) => {}
                    Ok(false) => {
                        report.cache_status = previous;
                        report.cached_at_millis = None;
                    }
                    Err(error) => {
                        report.warnings.push(format!("cache write failed: {error}"));
                        report.cache_status = "write_failed".to_owned();
                    }
                }
            }
            Arc::new(report)
        })
        .clone();
    drop(request);
    Arc::unwrap_or_clone(report)
}

#[derive(Deserialize, Serialize)]
struct Record<R = RepositoryScorecardReport> {
    schema_version: u64,
    saved_at_millis: u64,
    repo_root: String,
    remote_url: String,
    commit_sha: Option<String>,
    requested_mode: String,
    effective_mode: String,
    scorecard_version: Option<String>,
    source_timestamp: Option<String>,
    report: R,
}

fn record(path: &Path) -> Option<Record> {
    let file = File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > MAX_RECORD_BYTES {
        return None;
    }
    let mut bytes = Vec::new();
    file.take(MAX_RECORD_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 != metadata.len() {
        return None;
    }
    let record: Record = serde_json::from_slice(&bytes).ok()?;
    let report = &record.report;
    let key = scorecard_cache_lookup_key(report, &report.requested_mode);
    (record.schema_version == 1
        && path.file_stem()?.to_str()? == key
        && record.repo_root == report.repo_root
        && record.remote_url == report.remote_url
        && record.commit_sha == report.commit_sha
        && record.requested_mode == report.requested_mode
        && record.effective_mode == report.mode
        && record.scorecard_version == report.scorecard_version
        && record.source_timestamp == report.source_timestamp
        && report.cache_key.as_ref() == Some(&result_cache_key(report))
        && report.status == "ok")
        .then_some(record)
}

fn read(
    path: &Path,
    base: &RepositoryScorecardReport,
    now: u64,
) -> Option<RepositoryScorecardReport> {
    let record = record(path)?;
    let mut report = record.report;
    let age = now.checked_sub(record.saved_at_millis)?;
    if age > HARD_MAX_MILLIS
        || report.repo_root != base.repo_root
        || report.remote_url != base.remote_url
        || report.commit_sha != base.commit_sha
        || report.requested_mode != base.requested_mode
        || report.provider != base.provider
        || report.owner != base.owner
        || report.repo != base.repo
    {
        return None;
    }
    report.cache_status = if age > FRESH_MILLIS { "stale" } else { "hit" }.to_owned();
    report.cache_hit = true;
    report.cached_at_millis = Some(record.saved_at_millis);
    Some(report)
}

#[derive(PartialEq)]
struct FileStamp(u64, u64, SystemTime);

impl FileStamp {
    fn read(path: &Path) -> io::Result<Option<Self>> {
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_file() => Ok(Some(Self(meta.dev(), meta.ino(), meta.modified()?))),
            Ok(_) => Err(io::Error::other("expected a regular scorecard file")),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
}

fn save(
    dir: &Path,
    path: &Path,
    now: u64,
    report: &RepositoryScorecardReport,
    observed: Option<FileStamp>,
) -> io::Result<bool> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let bytes = serde_json::to_vec(&Record {
        schema_version: 1,
        saved_at_millis: now,
        repo_root: report.repo_root.clone(),
        remote_url: report.remote_url.clone(),
        commit_sha: report.commit_sha.clone(),
        requested_mode: report.requested_mode.clone(),
        effective_mode: report.mode.clone(),
        scorecard_version: report.scorecard_version.clone(),
        source_timestamp: report.source_timestamp.clone(),
        report,
    })?;
    if bytes.len() as u64 > MAX_RECORD_BYTES {
        return Err(io::Error::other("scorecard exceeds cache record limit"));
    }
    fs::create_dir_all(dir)?;
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let tmp = dir.join(format!(".scorecard-{}-{now}-{id}.tmp", std::process::id()));
    let directory = File::open(dir)?;
    let mut file = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| {
        file.write_all(&bytes)?;
        // Only writers serialize the rename and eviction. Readers always open
        // a complete generation, even while another process refreshes it.
        directory.lock()?;
        // A refresh may have completed while this scan was running.
        if FileStamp::read(path)? != observed {
            return Ok(false);
        }
        fs::rename(&tmp, path)?;
        Ok(true)
    })();
    if matches!(result, Ok(true)) {
        prune(dir, path, now)?;
    } else {
        fs::remove_file(tmp)?;
    }
    result
}

fn prune(dir: &Path, saved: &Path, now: u64) -> io::Result<()> {
    let mut files = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path != saved
            && path.extension().is_some_and(|ext| ext == "json")
            && let Some(stem) = path.file_stem().and_then(|s| s.to_str())
            && stem.len() == 16
            && stem
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            && entry.file_type()?.is_file()
        {
            files.push((entry.metadata()?.modified()?, path));
        }
    }
    // Stat recent files, and parse only potential victims. A matching name
    // alone does not grant ownership of an unrelated JSON file.
    files.sort_unstable_by(|a, b| b.cmp(a));
    let cutoff = UNIX_EPOCH + Duration::from_millis(now.saturating_sub(HARD_MAX_MILLIS));
    for (index, (modified, path)) in files.into_iter().enumerate() {
        if (index >= MAX_RECORDS - 1 || modified < cutoff)
            && let Some(record) = record(&path)
            && (index >= MAX_RECORDS - 1
                || now.saturating_sub(record.saved_at_millis) > HARD_MAX_MILLIS)
        {
            fs::remove_file(path)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;
