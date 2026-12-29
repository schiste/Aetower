use super::*;
use std::sync::{MutexGuard, TryLockError};

#[cfg(test)]
mod concurrency_tests;
mod retention;
use retention::JobRegistry;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum StorageScanMode {
    InstantCached,
    FastChangedOnly,
    DeepNative,
    ForensicVerified,
}

impl StorageScanMode {
    pub(super) fn parse(value: &str) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "instant" | "instant_cached" | "instant-cached" => Self::InstantCached,
            "deep" | "deep_native" | "deep-native" => Self::DeepNative,
            "deep_partial" | "deep-partial" => Self::DeepNative,
            "forensic" | "forensic_verified" | "forensic-verified" => Self::ForensicVerified,
            "forensic_partial" | "forensic-partial" => Self::ForensicVerified,
            _ => Self::FastChangedOnly,
        }
    }

    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::InstantCached => "instant_cached",
            Self::FastChangedOnly => "fast_changed_only",
            Self::DeepNative => "deep_native",
            Self::ForensicVerified => "forensic_verified",
        }
    }

    pub(super) fn result_scan_mode(self, partial: bool) -> &'static str {
        match (self, partial) {
            (Self::DeepNative, true) => "deep_partial",
            (Self::ForensicVerified, true) => "forensic_partial",
            _ => self.as_str(),
        }
    }

    pub(super) fn size_walk_entry_budget(self) -> u64 {
        match self {
            Self::InstantCached => 8_000,
            Self::FastChangedOnly => FAST_SIZE_WALK_MAX_ENTRIES,
            Self::DeepNative => DEEP_SIZE_WALK_MAX_ENTRIES,
            Self::ForensicVerified => FORENSIC_SIZE_WALK_MAX_ENTRIES,
        }
    }

    /// Retained rows in the report envelope. Fast scans are deliberately
    /// top-K; Complete/Forensic scans keep the full normal operator table and
    /// rely on the dedicated page API only for extreme (>10k row) machines.
    pub(super) fn report_item_limit(self, requested_limit: usize) -> usize {
        match self {
            Self::InstantCached | Self::FastChangedOnly => requested_limit.clamp(1, MAX_LIMIT),
            Self::DeepNative | Self::ForensicVerified => MAX_ITEMS_PAGE_LIMIT,
        }
    }

    /// Wall-clock budget for the artifact size walk. The ambient fast pass
    /// must stay snappy; Deep can end partial under a larger background
    /// budget. Forensic is a manual proof pass: it is progress/cancellation
    /// bounded instead of practically time-capped.
    pub(super) fn size_walk_time_budget(self) -> Duration {
        match self {
            Self::InstantCached | Self::FastChangedOnly => SCAN_TIME_BUDGET,
            Self::DeepNative => Duration::from_secs(180),
            Self::ForensicVerified => Duration::from_secs(24 * 60 * 60),
        }
    }

    /// Repository discovery is useful context for repo attribution, but it is
    /// not the storage walk itself. Quick scans keep this bounded tightly;
    /// Complete can end partial; Forensic should keep making progress until
    /// cancelled or verified.
    pub(super) fn repository_inventory_time_budget(self) -> Duration {
        match self {
            Self::InstantCached | Self::FastChangedOnly => REPOSITORY_INVENTORY_TIME_BUDGET,
            Self::DeepNative => Duration::from_secs(180),
            Self::ForensicVerified => Duration::from_secs(24 * 60 * 60),
        }
    }

    pub(super) fn scan_latency_warn_millis(self) -> u64 {
        match self {
            Self::InstantCached | Self::FastChangedOnly => STORAGE_SCAN_LATENCY_WARN_MILLIS,
            Self::DeepNative => 240_000,
            Self::ForensicVerified => 600_000,
        }
    }

    pub(super) fn scan_latency_critical_millis(self) -> u64 {
        match self {
            Self::InstantCached | Self::FastChangedOnly => STORAGE_SCAN_LATENCY_CRITICAL_MILLIS,
            Self::DeepNative => 480_000,
            Self::ForensicVerified => 900_000,
        }
    }

    pub(super) fn payload_warn_bytes(self) -> u64 {
        match self {
            Self::InstantCached | Self::FastChangedOnly => STORAGE_PAYLOAD_WARN_BYTES,
            Self::DeepNative | Self::ForensicVerified => 8 * 1024 * 1024,
        }
    }

    pub(super) fn payload_critical_bytes(self) -> u64 {
        match self {
            Self::InstantCached | Self::FastChangedOnly => STORAGE_PAYLOAD_CRITICAL_BYTES,
            Self::DeepNative | Self::ForensicVerified => 16 * 1024 * 1024,
        }
    }

    /// Minimum walk slice granted to each root regardless of how much of the
    /// overall walk budget earlier roots consumed. Keeps one huge early root
    /// (e.g. ~/Repositories) from starving every later root to zero; the
    /// outer loop's overall-budget check still bounds total walk time.
    pub(super) fn per_root_slice_floor(self) -> Duration {
        match self {
            Self::InstantCached | Self::FastChangedOnly => Duration::from_millis(500),
            Self::DeepNative => Duration::from_secs(2),
            Self::ForensicVerified => Duration::from_secs(10),
        }
    }

    /// Directory-visit cap for a single `scan_root` call. Instant/Fast keep
    /// the historical 25k cap for snappiness; Complete is allowed to be
    /// partial. Forensic has no practical count cap and relies on cancellation
    /// plus throttled checkpoints.
    pub(super) fn dir_budget(self) -> u64 {
        match self {
            Self::InstantCached | Self::FastChangedOnly => MAX_DIRECTORIES,
            Self::DeepNative => 100_000,
            Self::ForensicVerified => PRACTICALLY_UNBOUNDED_SCAN_COUNT,
        }
    }

    pub(super) fn verify_source_control(self) -> bool {
        matches!(self, Self::ForensicVerified)
    }

    pub(super) fn collect_git_status(self) -> bool {
        matches!(self, Self::ForensicVerified)
    }

    /// Whether the size walk may ANSWER from cached directory sizes in the
    /// persistent `StorageSizeIndex`. Deep/Forensic must walk fresh, so they
    /// never read cached sizes — but every mode still PERSISTS its findings
    /// into the index so `instant_cached` readers (overview, launch repaint)
    /// always see the freshest scan.
    pub(super) fn serve_sizes_from_index(self) -> bool {
        matches!(self, Self::InstantCached | Self::FastChangedOnly)
    }

    pub(super) fn native_metadata_strategy(self) -> &'static str {
        match self {
            Self::DeepNative | Self::ForensicVerified if cfg!(target_os = "macos") => {
                "macos_native_metadata"
            }
            Self::DeepNative | Self::ForensicVerified => "std_metadata_fallback",
            _ => "std_metadata",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum StorageScanJobStatusKind {
    Queued,
    Running,
    PausedQueued,
    Paused,
    Cancelled,
    Complete,
    Failed,
}

impl StorageScanJobStatusKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Running => "running",
            Self::PausedQueued | Self::Paused => "paused",
            Self::Cancelled => "cancelled",
            Self::Complete => "complete",
            Self::Failed => "failed",
        }
    }

    fn is_active(self) -> bool {
        matches!(
            self,
            Self::Queued | Self::Running | Self::PausedQueued | Self::Paused
        )
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(crate) struct StorageScanJobProgress {
    pub(super) phase: String,
    pub(super) scanned_files: u64,
    pub(super) scanned_directories: u64,
    pub(super) scanned_bytes: u64,
    current_path_hint: Option<String>,
    eta_millis: Option<u64>,
    updated_at_millis: u64,
    throttle_reason: Option<String>,
}

impl StorageScanJobProgress {
    pub(super) fn new(now_millis: u64, throttle_reason: Option<String>) -> Self {
        Self {
            phase: "queued".to_owned(),
            scanned_files: 0,
            scanned_directories: 0,
            scanned_bytes: 0,
            current_path_hint: None,
            eta_millis: None,
            updated_at_millis: now_millis,
            throttle_reason,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub(crate) struct StorageScanJobResponse {
    job_id: String,
    status: String,
    coalesced: bool,
    result_available: bool,
    error_message: Option<String>,
    started_at_millis: u64,
    updated_at_millis: u64,
    completed_at_millis: Option<u64>,
    roots: Vec<String>,
    max_depth: usize,
    limit: usize,
    mode: String,
    throttle_hint: String,
    volume_key: String,
    resumed_from_partial: bool,
    partial_state_available: bool,
    persisted_at_millis: Option<u64>,
    recovered_files: u64,
    recovered_directories: u64,
    recovered_bytes: u64,
    progress: StorageScanJobProgress,
}

#[derive(Clone, Debug)]
pub(super) struct StorageScanJobRequest {
    roots: Vec<String>,
    pub(super) normalized_roots: Vec<String>,
    pub(super) dirty_paths: Vec<String>,
    pub(super) max_depth: usize,
    pub(super) limit: usize,
    pub(super) mode: StorageScanMode,
    pub(super) throttle_hint: String,
    pub(super) signature: String,
    pub(super) volume_key: String,
}

impl StorageScanJobRequest {
    pub(super) fn new(
        roots: Vec<String>,
        max_depth: usize,
        limit: usize,
        mode: &str,
        throttle_hint: &str,
        dirty_paths: Vec<String>,
    ) -> Self {
        let mode = StorageScanMode::parse(mode);
        let normalized_roots = normalize_roots(roots.clone())
            .into_iter()
            .map(|root| root.display().to_string())
            .collect::<Vec<_>>();
        let dirty_paths = normalize_dirty_paths(dirty_paths);
        let max_depth = max_depth.clamp(1, 12);
        let limit = limit.clamp(1, MAX_LIMIT);
        let throttle_hint = throttle_hint.trim().to_ascii_lowercase();
        let volume_key = storage_scan_volume_key(&normalized_roots);
        let signature = format!(
            "{}|{}|{}|{}|{}|{}",
            normalized_roots.join("\u{1f}"),
            dirty_paths.join("\u{1f}"),
            max_depth,
            limit,
            mode.as_str(),
            throttle_hint
        );
        Self {
            roots,
            normalized_roots,
            dirty_paths,
            max_depth,
            limit,
            mode,
            throttle_hint,
            signature,
            volume_key,
        }
    }
}

#[derive(Clone, Debug)]
struct StorageScanJobState {
    status: StorageScanJobStatusKind,
    progress: StorageScanJobProgress,
    result_json: Option<String>,
    error_message: Option<String>,
    started_at_millis: u64,
    updated_at_millis: u64,
    completed_at_millis: Option<u64>,
    persisted_at_millis: Option<u64>,
    last_progress_persist_millis: u64,
    resumed_from_partial: bool,
    recovered_files: u64,
    recovered_directories: u64,
    recovered_bytes: u64,
}

impl StorageScanJobState {
    fn new(
        now_millis: u64,
        throttle_reason: Option<String>,
        persisted_state: Option<&StorageScanPersistedState>,
    ) -> Self {
        let recovered_progress = persisted_state.map(|state| &state.progress);
        Self {
            status: StorageScanJobStatusKind::Queued,
            progress: StorageScanJobProgress::new(now_millis, throttle_reason),
            result_json: None,
            error_message: None,
            started_at_millis: now_millis,
            updated_at_millis: now_millis,
            completed_at_millis: None,
            persisted_at_millis: persisted_state.map(|state| state.persisted_at_millis),
            last_progress_persist_millis: persisted_state
                .map(|state| state.persisted_at_millis)
                .unwrap_or_default(),
            resumed_from_partial: persisted_state.is_some(),
            recovered_files: recovered_progress
                .map(|progress| progress.scanned_files)
                .unwrap_or_default(),
            recovered_directories: recovered_progress
                .map(|progress| progress.scanned_directories)
                .unwrap_or_default(),
            recovered_bytes: recovered_progress
                .map(|progress| progress.scanned_bytes)
                .unwrap_or_default(),
        }
    }
}

#[derive(Debug)]
struct InvalidStateTransitionError;

enum ScanEvent {
    Work(&'static str),
    Pause,
    Resume,
    Cancel,
    Finish(String),
    Fail(String),
}

impl StorageScanJobStatusKind {
    fn next(self, event: &ScanEvent) -> Result<Self, InvalidStateTransitionError> {
        use ScanEvent::*;
        use StorageScanJobStatusKind::*;
        match (self, event) {
            (Queued | Running, Work(_)) => Ok(Running),
            (PausedQueued | Paused, Work(_)) => Ok(Paused),
            (Queued, Pause) => Ok(PausedQueued),
            (Running, Pause) => Ok(Paused),
            (PausedQueued, Resume) => Ok(Queued),
            (Paused, Resume) => Ok(Running),
            (Running | Paused, Finish(_)) => Ok(Complete),
            (Queued | PausedQueued | Running | Paused, Fail(_)) => Ok(Failed),
            (Queued | PausedQueued | Running | Paused, Cancel) => Ok(Cancelled),
            _ => Err(InvalidStateTransitionError),
        }
    }
}

#[derive(Debug)]
pub(super) struct StorageScanControl(Mutex<StorageScanJobStatusKind>);

impl StorageScanControl {
    pub(super) fn new() -> Self {
        Self(Mutex::new(StorageScanJobStatusKind::Queued))
    }

    #[cfg(test)]
    pub(super) fn cancel(&self) {
        *lock_or_recover(&self.0) = StorageScanJobStatusKind::Cancelled;
    }

    fn is_cancelled(&self) -> bool {
        *lock_or_recover(&self.0) == StorageScanJobStatusKind::Cancelled
    }

    fn wait_until_runnable(&self) -> bool {
        loop {
            let status = *lock_or_recover(&self.0);
            match status {
                StorageScanJobStatusKind::PausedQueued | StorageScanJobStatusKind::Paused => {
                    thread::sleep(STORAGE_SCAN_PAUSE_POLL)
                }
                _ => return status.is_active(),
            }
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct StorageScanThrottle {
    pub(super) sleep_every_checkpoints: u64,
    pub(super) sleep_millis: u64,
    pub(super) reason: Option<String>,
}

impl StorageScanThrottle {
    pub(super) fn for_request(request: &StorageScanJobRequest) -> Self {
        let mut sleep_every_checkpoints = match request.mode {
            StorageScanMode::InstantCached | StorageScanMode::FastChangedOnly => 0,
            StorageScanMode::DeepNative => 256,
            StorageScanMode::ForensicVerified => 128,
        };
        let mut sleep_millis = match request.mode {
            StorageScanMode::InstantCached | StorageScanMode::FastChangedOnly => 0,
            StorageScanMode::DeepNative => 2,
            StorageScanMode::ForensicVerified => 5,
        };
        let mut reasons = Vec::new();
        let has_external_or_network_root = request
            .normalized_roots
            .iter()
            .any(|root| is_network_storage_path(Path::new(root)));
        let has_cloud_root = request
            .normalized_roots
            .iter()
            .any(|root| is_cloud_storage_path(Path::new(root)));
        if has_external_or_network_root {
            sleep_every_checkpoints = 96;
            sleep_millis = sleep_millis.max(8);
            reasons.push("external-or-secondary-volume");
        }
        if has_cloud_root {
            sleep_every_checkpoints = sleep_every_checkpoints.clamp(64, 128);
            sleep_millis = sleep_millis.max(10);
            reasons.push("cloud-root");
        }
        if request.throttle_hint.contains("battery") {
            sleep_every_checkpoints = 96;
            sleep_millis = sleep_millis.max(8);
            reasons.push("battery");
        }
        if request.throttle_hint.contains("thermal") || request.throttle_hint.contains("pressure") {
            sleep_every_checkpoints = 64;
            sleep_millis = sleep_millis.max(12);
            reasons.push("thermal-pressure");
        }
        if request.throttle_hint.contains("network") {
            sleep_every_checkpoints = 64;
            sleep_millis = sleep_millis.max(12);
            reasons.push("network");
        }
        if request.throttle_hint.contains("cloud") {
            sleep_every_checkpoints = 64;
            sleep_millis = sleep_millis.max(12);
            reasons.push("cloud");
        }
        Self {
            sleep_every_checkpoints,
            sleep_millis,
            reason: if reasons.is_empty() {
                None
            } else {
                Some(reasons.join(","))
            },
        }
    }

    fn maybe_sleep(&self, checkpoint_index: u64, control: &StorageScanControl) {
        if self.sleep_every_checkpoints == 0 || self.sleep_millis == 0 {
            return;
        }
        if checkpoint_index == 0 || !checkpoint_index.is_multiple_of(self.sleep_every_checkpoints) {
            return;
        }
        let mut remaining = self.sleep_millis;
        while remaining > 0 && !control.is_cancelled() {
            let slice = remaining.min(10);
            thread::sleep(Duration::from_millis(slice));
            remaining -= slice;
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct StorageScanRuntimeContext {
    control: Arc<StorageScanControl>,
    progress: Arc<Mutex<StorageScanJobProgress>>,
    throttle: StorageScanThrottle,
    checkpoint_count: Arc<AtomicU64>,
}

impl StorageScanRuntimeContext {
    pub(super) fn new(
        control: Arc<StorageScanControl>,
        progress: Arc<Mutex<StorageScanJobProgress>>,
        throttle: StorageScanThrottle,
    ) -> Self {
        Self {
            control,
            progress,
            throttle,
            checkpoint_count: Arc::new(AtomicU64::new(0)),
        }
    }

    pub(super) fn checkpoint(
        &self,
        phase: &str,
        path_hint: Option<&Path>,
        file_increment: u64,
        directory_increment: u64,
        byte_increment: u64,
    ) -> bool {
        if !self.control.wait_until_runnable() {
            return false;
        }
        let checkpoint_index = self
            .checkpoint_count
            .fetch_add(1, AtomicOrdering::Relaxed)
            .saturating_add(1);
        {
            let mut progress = lock_or_recover(&self.progress);
            progress.phase = phase.to_owned();
            progress.scanned_files = progress.scanned_files.saturating_add(file_increment);
            progress.scanned_directories = progress
                .scanned_directories
                .saturating_add(directory_increment);
            progress.scanned_bytes = progress.scanned_bytes.saturating_add(byte_increment);
            if let Some(path_hint) = path_hint {
                progress.current_path_hint = Some(path_hint.display().to_string());
            }
            progress.updated_at_millis = storage_now_millis();
        }
        self.throttle.maybe_sleep(checkpoint_index, &self.control);
        !self.control.is_cancelled()
    }

    pub(super) fn set_phase(&self, phase: &str, path_hint: Option<&Path>) -> bool {
        if !self.control.wait_until_runnable() {
            return false;
        }
        {
            let mut progress = lock_or_recover(&self.progress);
            progress.phase = phase.to_owned();
            if let Some(path_hint) = path_hint {
                progress.current_path_hint = Some(path_hint.display().to_string());
            }
            progress.updated_at_millis = storage_now_millis();
        }
        !self.control.is_cancelled()
    }
}

struct StorageScanJob {
    id: String,
    request: StorageScanJobRequest,
    control: Arc<StorageScanControl>,
    progress: Arc<Mutex<StorageScanJobProgress>>,
    // Serialize candidate creation, persistence and publication per job. Readers
    // see the last published snapshot without waiting on the SQLite writer.
    writer: Mutex<()>,
    state: Mutex<StorageScanJobState>,
}

impl StorageScanJob {
    fn new(
        id: String,
        request: StorageScanJobRequest,
        persisted_state: Option<StorageScanPersistedState>,
    ) -> Arc<Self> {
        let now_millis = storage_now_millis();
        let throttle = StorageScanThrottle::for_request(&request);
        let progress = StorageScanJobProgress::new(now_millis, throttle.reason.clone());
        Arc::new(Self {
            id,
            request,
            control: Arc::new(StorageScanControl::new()),
            progress: Arc::new(Mutex::new(progress.clone())),
            writer: Mutex::new(()),
            state: Mutex::new(StorageScanJobState::new(
                now_millis,
                throttle.reason.clone(),
                persisted_state.as_ref(),
            )),
        })
    }

    fn response(&self, coalesced: bool) -> StorageScanJobResponse {
        let state = lock_or_recover(&self.state);
        StorageScanJobResponse {
            job_id: self.id.clone(),
            status: state.status.as_str().to_owned(),
            coalesced,
            result_available: state.result_json.is_some(),
            error_message: state.error_message.clone(),
            started_at_millis: state.started_at_millis,
            updated_at_millis: state.updated_at_millis,
            completed_at_millis: state.completed_at_millis,
            roots: self.request.normalized_roots.clone(),
            max_depth: self.request.max_depth,
            limit: self.request.limit,
            mode: self.request.mode.as_str().to_owned(),
            throttle_hint: self.request.throttle_hint.clone(),
            volume_key: self.request.volume_key.clone(),
            resumed_from_partial: state.resumed_from_partial,
            partial_state_available: state.resumed_from_partial
                || state.persisted_at_millis.is_some(),
            persisted_at_millis: state.persisted_at_millis,
            recovered_files: state.recovered_files,
            recovered_directories: state.recovered_directories,
            recovered_bytes: state.recovered_bytes,
            progress: state.progress.clone(),
        }
    }

    fn active_state(&self) -> Option<StorageScanJobState> {
        let state = lock_or_recover(&self.state);
        // A terminal result can contain a large report and must stay frozen.
        state.status.is_active().then(|| state.clone())
    }

    fn persist_and_publish(
        &self,
        _writer: MutexGuard<'_, ()>,
        mut state: StorageScanJobState,
        force: bool,
        persist: impl FnOnce(StorageScanPersistedRecord) -> Result<u64, String>,
    ) {
        if force
            || state.last_progress_persist_millis == 0
            || storage_now_millis().saturating_sub(state.last_progress_persist_millis)
                >= STORAGE_SCAN_PROGRESS_PERSIST_INTERVAL_MILLIS
        {
            let record = StorageScanPersistedRecord {
                job_id: self.id.clone(),
                signature: self.request.signature.clone(),
                volume_key: self.request.volume_key.clone(),
                roots: self.request.normalized_roots.clone(),
                dirty_paths: self.request.dirty_paths.clone(),
                max_depth: self.request.max_depth,
                limit: self.request.limit,
                mode: self.request.mode.as_str().to_owned(),
                throttle_hint: self.request.throttle_hint.clone(),
                status: state.status.as_str().to_owned(),
                progress: state.progress.clone(),
                started_at_millis: state.started_at_millis,
                updated_at_millis: state.updated_at_millis,
                completed_at_millis: state.completed_at_millis,
                result_available: state.result_json.is_some(),
                resume_available: state.status.is_active(),
            };
            match persist(record) {
                Ok(persisted_at_millis) => {
                    state.persisted_at_millis = Some(persisted_at_millis);
                    state.last_progress_persist_millis = persisted_at_millis;
                }
                Err(_) => {
                    // Persistence is best effort. Retain the last successful
                    // timestamp and keep paths and database details private.
                    let _ = writeln!(
                        std::io::stderr(),
                        "storage_scan_persist_failed job={} status={}",
                        self.id,
                        state.status.as_str()
                    );
                }
            }
        }
        *lock_or_recover(&self.state) = state;
    }

    fn apply(&self, event: ScanEvent) -> bool {
        self.apply_with(event, StorageScanStateStore::persist)
    }

    fn apply_with(
        &self,
        event: ScanEvent,
        persist: impl FnOnce(StorageScanPersistedRecord) -> Result<u64, String>,
    ) -> bool {
        // Keep the accepted snapshot frozen once a terminal event wins.
        // Late callbacks and repeated commands return the unchanged response.
        let writer = lock_or_recover(&self.writer);
        let Some(mut state) = self.active_state() else {
            return false;
        };
        let Ok(next) = state.status.next(&event) else {
            return false;
        };
        let mut progress = lock_or_recover(&self.progress);
        let now = storage_now_millis();
        match event {
            ScanEvent::Work(phase) => progress.phase = phase.to_owned(),
            ScanEvent::Pause | ScanEvent::Resume => {}
            ScanEvent::Cancel => progress.phase = "cancelled".to_owned(),
            ScanEvent::Finish(json) => {
                progress.phase = "complete".to_owned();
                state.result_json = Some(json);
            }
            ScanEvent::Fail(error) => {
                progress.phase = "failed".to_owned();
                state.error_message = Some(error);
            }
        }
        progress.updated_at_millis = now;
        state.status = next;
        *lock_or_recover(&self.control.0) = next;
        state.progress = progress.clone();
        state.updated_at_millis = now;
        state.completed_at_millis = (!next.is_active()).then_some(now);
        drop(progress);
        self.persist_and_publish(writer, state, true, persist);
        true
    }

    fn refresh_progress(&self) {
        let writer = match self.writer.try_lock() {
            Ok(writer) => writer,
            Err(TryLockError::WouldBlock) => return,
            Err(TryLockError::Poisoned(error)) => error.into_inner(),
        };
        let Some(mut state) = self.active_state() else {
            return;
        };
        state.progress = lock_or_recover(&self.progress).clone();
        state.updated_at_millis = storage_now_millis();
        self.persist_and_publish(writer, state, false, StorageScanStateStore::persist);
    }
}

struct StorageScanJobManager {
    next_id: AtomicU64,
    jobs: Mutex<JobRegistry>,
    active_volume_keys: Mutex<BTreeSet<String>>,
    volume_condvar: Condvar,
}

impl StorageScanJobManager {
    fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            jobs: Mutex::default(),
            active_volume_keys: Mutex::new(BTreeSet::new()),
            volume_condvar: Condvar::new(),
        }
    }

    fn start(
        &'static self,
        roots: Vec<String>,
        max_depth: usize,
        limit: usize,
        mode: &str,
        throttle_hint: &str,
        dirty_paths: Vec<String>,
    ) -> StorageScanJobResponse {
        let request =
            StorageScanJobRequest::new(roots, max_depth, limit, mode, throttle_hint, dirty_paths);
        self.expire_finished();
        let existing =
            Self::find_active_by_signature(&lock_or_recover(&self.jobs), &request.signature);
        if let Some(existing) = existing {
            return existing.response(true);
        }

        let persisted_state = StorageScanStateStore::load_resume_candidate(&request.signature);
        let sequence = self.next_id.fetch_add(1, AtomicOrdering::Relaxed);
        let job_id = format!("storage-scan-{}-{sequence}", storage_now_millis());
        let job = StorageScanJob::new(job_id, request, persisted_state);
        let writer = lock_or_recover(&job.writer);
        if let Some(existing) = self.reserve_or_existing(&job) {
            return existing.response(true);
        }
        if let Some(initial) = job.active_state() {
            job.persist_and_publish(writer, initial, true, StorageScanStateStore::persist);
        }

        let job_for_thread = Arc::clone(&job);
        #[cfg(test)]
        let index = state_store::TestIndex::current();
        match thread::Builder::new()
            .name("aetower-storage-scan".to_owned())
            .spawn(move || {
                #[cfg(test)]
                let _scope = index.enter();
                run_storage_scan_job(self, Arc::clone(&job_for_thread));
                self.retire(&job_for_thread);
                self.expire_finished();
            }) {
            Ok(handle) => {
                lock_or_recover(&self.jobs)
                    .workers
                    .insert(job.id.clone(), handle);
            }
            Err(error) => {
                job.apply(ScanEvent::Fail(format!(
                    "failed to spawn storage scan job: {error}"
                )));
                self.retire(&job);
            }
        }
        job.response(false)
    }

    fn status(&self, job_id: &str) -> Option<StorageScanJobResponse> {
        self.job(job_id).map(|job| {
            job.refresh_progress();
            job.response(false)
        })
    }

    fn pause(&self, job_id: &str) -> Option<StorageScanJobResponse> {
        self.job(job_id).map(|job| {
            job.apply(ScanEvent::Pause);
            job.response(false)
        })
    }

    fn resume(&self, job_id: &str) -> Option<StorageScanJobResponse> {
        self.job(job_id).map(|job| {
            job.apply(ScanEvent::Resume);
            self.volume_condvar.notify_all();
            job.response(false)
        })
    }

    fn cancel(&self, job_id: &str) -> Option<StorageScanJobResponse> {
        self.job(job_id).map(|job| {
            job.apply(ScanEvent::Cancel);
            self.retire(&job);
            self.volume_condvar.notify_all();
            job.response(false)
        })
    }

    fn result(&self, job_id: &str) -> Result<String, String> {
        let Some(job) = self.job(job_id) else {
            return Err(format!("storage scan job not found: {job_id}"));
        };
        job.refresh_progress();
        let state = lock_or_recover(&job.state);
        match state.status {
            StorageScanJobStatusKind::Complete => state
                .result_json
                .clone()
                .ok_or_else(|| "storage scan completed without a result".to_owned()),
            StorageScanJobStatusKind::Failed => Err(state
                .error_message
                .clone()
                .unwrap_or_else(|| "storage scan failed".to_owned())),
            StorageScanJobStatusKind::Cancelled => Err("storage scan was cancelled".to_owned()),
            _ => Err(format!("storage scan is still {}", state.status.as_str())),
        }
    }

    fn job(&self, job_id: &str) -> Option<Arc<StorageScanJob>> {
        self.expire_finished();
        lock_or_recover(&self.jobs).get(job_id).cloned()
    }

    // The initial lookup is a fast path only. A peer can win while we load
    // resume data, so recheck and register under one guard before doing I/O.
    fn reserve_or_existing(&self, candidate: &Arc<StorageScanJob>) -> Option<Arc<StorageScanJob>> {
        let mut jobs = lock_or_recover(&self.jobs);
        if let Some(existing) = Self::find_active_by_signature(&jobs, &candidate.request.signature)
        {
            return Some(existing);
        }
        jobs.insert(Arc::clone(candidate));
        None
    }

    fn find_active_by_signature(
        jobs: &JobRegistry,
        signature: &str,
    ) -> Option<Arc<StorageScanJob>> {
        jobs.active
            .values()
            .find(|job| {
                job.request.signature == signature && lock_or_recover(&job.state).status.is_active()
            })
            .cloned()
    }

    fn acquire_volume_slot(&self, job: &StorageScanJob) -> bool {
        let mut active = lock_or_recover(&self.active_volume_keys);
        while active.contains(&job.request.volume_key) {
            if job.control.is_cancelled() {
                return false;
            }
            let (next_active, _) = self
                .volume_condvar
                .wait_timeout(active, STORAGE_SCAN_QUEUE_POLL)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            active = next_active;
        }
        if job.control.is_cancelled() {
            return false;
        }
        active.insert(job.request.volume_key.clone());
        true
    }

    fn release_volume_slot(&self, volume_key: &str) {
        lock_or_recover(&self.active_volume_keys).remove(volume_key);
        self.volume_condvar.notify_all();
    }
}

fn storage_scan_jobs() -> &'static StorageScanJobManager {
    static JOBS: OnceLock<StorageScanJobManager> = OnceLock::new();
    JOBS.get_or_init(StorageScanJobManager::new)
}

fn run_storage_scan_job(manager: &'static StorageScanJobManager, job: Arc<StorageScanJob>) {
    if !manager.acquire_volume_slot(&job) {
        job.apply(ScanEvent::Cancel);
        return;
    }

    if !job.apply(ScanEvent::Work(STORAGE_SCAN_PHASE_REPOSITORY_INVENTORY))
        || job.control.is_cancelled()
    {
        manager.release_volume_slot(&job.request.volume_key);
        return;
    }
    let result = std::panic::catch_unwind({
        let job = Arc::clone(&job);
        move || {
            let throttle = StorageScanThrottle::for_request(&job.request);
            let runtime = StorageScanRuntimeContext::new(
                Arc::clone(&job.control),
                Arc::clone(&job.progress),
                throttle,
            );
            let report = build_storage_hygiene_verification_report_with_options(
                job.request.roots.clone(),
                StorageHygieneOptions {
                    max_depth: job.request.max_depth,
                    limit: job.request.limit,
                    mode: job.request.mode,
                    runtime: Some(runtime),
                    dirty_paths: job.request.dirty_paths.clone(),
                },
            );
            if !job.apply(ScanEvent::Work(STORAGE_SCAN_PHASE_FINALIZING))
                || job.control.is_cancelled()
            {
                return Err("cancelled".to_owned());
            }
            finalize_storage_report_json(report)
        }
    });

    manager.release_volume_slot(&job.request.volume_key);

    match result {
        Ok(Ok(json)) => {
            if job.control.is_cancelled() {
                job.apply(ScanEvent::Cancel);
            } else {
                job.apply(ScanEvent::Finish(json));
            }
        }
        Ok(Err(error)) if error == "cancelled" => {
            job.apply(ScanEvent::Cancel);
        }
        Ok(Err(error)) => {
            job.apply(ScanEvent::Fail(error));
        }
        Err(_) => {
            job.apply(ScanEvent::Fail("storage scan job panicked".to_owned()));
        }
    }
}

fn storage_scan_volume_key(normalized_roots: &[String]) -> String {
    let mut device_ids = BTreeSet::new();
    for root in normalized_roots {
        if let Ok(metadata) = fs::symlink_metadata(root) {
            device_ids.insert(metadata.dev().to_string());
        }
    }
    if device_ids.is_empty() {
        format!("roots:{}", normalized_roots.join("\u{1f}"))
    } else {
        format!(
            "dev:{}",
            device_ids.into_iter().collect::<Vec<_>>().join(",")
        )
    }
}

pub fn storage_scan_start_json(
    roots: Vec<String>,
    max_depth: usize,
    limit: usize,
    mode: &str,
    throttle_hint: &str,
    dirty_paths: Vec<String>,
) -> Result<String, String> {
    serde_json::to_string(&storage_scan_jobs().start(
        roots,
        max_depth,
        limit,
        mode,
        throttle_hint,
        dirty_paths,
    ))
    .map_err(|error| error.to_string())
}

pub fn storage_scan_status_json(job_id: &str) -> Result<String, String> {
    let response = storage_scan_jobs()
        .status(job_id)
        .ok_or_else(|| format!("storage scan job not found: {job_id}"))?;
    serde_json::to_string(&response).map_err(|error| error.to_string())
}

pub fn storage_scan_cancel_json(job_id: &str) -> Result<String, String> {
    let response = storage_scan_jobs()
        .cancel(job_id)
        .ok_or_else(|| format!("storage scan job not found: {job_id}"))?;
    serde_json::to_string(&response).map_err(|error| error.to_string())
}

pub fn storage_scan_pause_json(job_id: &str) -> Result<String, String> {
    let response = storage_scan_jobs()
        .pause(job_id)
        .ok_or_else(|| format!("storage scan job not found: {job_id}"))?;
    serde_json::to_string(&response).map_err(|error| error.to_string())
}

pub fn storage_scan_resume_json(job_id: &str) -> Result<String, String> {
    let response = storage_scan_jobs()
        .resume(job_id)
        .ok_or_else(|| format!("storage scan job not found: {job_id}"))?;
    serde_json::to_string(&response).map_err(|error| error.to_string())
}

pub fn storage_scan_result_json(job_id: &str) -> Result<String, String> {
    storage_scan_jobs().result(job_id)
}

#[test]
fn scan_terminal_publication_waits_for_persistence() {
    let request = StorageScanJobRequest::new(
        vec!["/tmp".to_owned()],
        1,
        1,
        "fast_changed_only",
        "normal",
        Vec::new(),
    );
    let job = StorageScanJob::new("publication".to_owned(), request, None);
    assert!(job.apply_with(ScanEvent::Work("scan"), |_| Ok(11)));
    let (started, writing) = std::sync::mpsc::channel();
    let (resume, paused) = std::sync::mpsc::channel();
    let worker = Arc::clone(&job);
    thread::scope(|scope| {
        let writer = scope.spawn(move || {
            worker.apply_with(ScanEvent::Finish("{}".to_owned()), |record| {
                assert!(started.send(record).is_ok());
                assert!(paused.recv_timeout(Duration::from_secs(5)).is_ok());
                Ok(22)
            })
        });
        let Ok(pending) = writing.recv_timeout(Duration::from_secs(5)) else {
            panic!("terminal write did not begin");
        };
        assert_eq!(pending.status, "complete");
        assert!(pending.result_available);
        assert!(!pending.resume_available);
        assert!(job.progress.try_lock().is_ok());
        assert!(job.state.try_lock().is_ok());
        job.refresh_progress();
        let previous = job.response(false);
        assert_eq!(previous.status, "running");
        assert_eq!(previous.progress.phase, "scan");
        assert_eq!(previous.persisted_at_millis, Some(11));
        assert!(!previous.result_available);
        assert!(resume.send(()).is_ok());
        assert!(matches!(writer.join(), Ok(true)));
    });
    let published = job.response(false);
    assert_eq!(published.status, "complete");
    assert!(published.result_available);
    assert_eq!(published.persisted_at_millis, Some(22));
    assert!(!job.apply_with(ScanEvent::Work("late"), |_| panic!("late persistence")));
}

#[test]
fn scan_cancel_survives_failed_persistence_and_prevents_work_on_free_volume() {
    let request = StorageScanJobRequest::new(
        vec!["/tmp".to_owned()],
        1,
        1,
        "fast_changed_only",
        "normal",
        Vec::new(),
    );
    let job = StorageScanJob::new("cancel-before-work".to_owned(), request, None);
    assert!(job.apply_with(ScanEvent::Pause, |_| Ok(11)));
    assert!(job.apply_with(ScanEvent::Cancel, |_| {
        assert!(job.control.is_cancelled());
        Err("write failed".to_owned())
    }));
    let response = job.response(false);
    assert_eq!(response.status, "cancelled");
    assert_eq!(response.persisted_at_millis, Some(11));
    let manager = StorageScanJobManager::new();
    assert!(!manager.acquire_volume_slot(&job));
    assert!(lock_or_recover(&manager.active_volume_keys).is_empty());
    assert!(!job.apply_with(ScanEvent::Work("late"), |_| panic!("late persistence")));
}

#[test]
fn scan_transition_matrix() {
    use ScanEvent::*;
    use StorageScanJobStatusKind::*;
    let events = [
        Work("scan"),
        Pause,
        Resume,
        Cancel,
        Finish(String::new()),
        Fail(String::new()),
    ];
    let none = None;
    for (from, expected) in [
        (
            Queued,
            [
                Some(Running),
                Some(PausedQueued),
                none,
                Some(Cancelled),
                none,
                Some(Failed),
            ],
        ),
        (
            PausedQueued,
            [
                Some(Paused),
                none,
                Some(Queued),
                Some(Cancelled),
                none,
                Some(Failed),
            ],
        ),
        (
            Running,
            [
                Some(Running),
                Some(Paused),
                none,
                Some(Cancelled),
                Some(Complete),
                Some(Failed),
            ],
        ),
        (
            Paused,
            [
                Some(Paused),
                none,
                Some(Running),
                Some(Cancelled),
                Some(Complete),
                Some(Failed),
            ],
        ),
        (Complete, [none; 6]),
        (Cancelled, [none; 6]),
        (Failed, [none; 6]),
    ] {
        for (index, event) in events.iter().enumerate() {
            assert_eq!(
                from.next(event).ok(),
                expected[index],
                "{from:?}, event {index}"
            );
        }
    }
}
