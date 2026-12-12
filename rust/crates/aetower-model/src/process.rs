use std::collections::BTreeMap;
use std::sync::Arc;

use serde::{Deserialize, Serialize};

/// Stable identity metadata for a process (name, executable, command line,
/// user). These strings only change when a PID is recycled, so the collector
/// caches them per-PID behind an `Arc` and every tick's `RawProcessSample`
/// shares the same allocation instead of deep-cloning four strings per
/// process per tick.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProcessIdentity {
    pub name: String,
    pub exe: Option<String>,
    pub cmd: Vec<String>,
    #[serde(default)]
    pub user: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RawProcessSample {
    pub pid: u32,
    pub parent_pid: Option<u32>,
    pub start_time_millis: u64,
    /// Shared identity strings. `#[serde(flatten)]` keeps the JSON shape
    /// flat (`name`/`exe`/`cmd`/`user` stay top-level keys), so existing
    /// fixtures and persisted JSON round-trip unchanged.
    #[serde(flatten)]
    pub identity: Arc<ProcessIdentity>,
    pub cpu_percent: f32,
    pub memory_bytes: u64,
    #[serde(default)]
    pub memory_physical_footprint_bytes: u64,
    /// Per-second disk throughput (the tick's byte delta divided by the real
    /// elapsed interval), so aggregation is a plain sum of rates.
    pub disk_read_bps: u64,
    pub disk_write_bps: u64,
    #[serde(default)]
    pub wakeups_per_second: f32,
    /// Per-second energy draw in nanojoules (= nanowatts). Derived from
    /// the delta of `ri_billed_energy` between ticks. Zero when the
    /// process just spawned, the kernel does not support V4, or the
    /// platform is not macOS.
    #[serde(default)]
    pub energy_nj_per_s: f64,
    #[serde(default)]
    pub cwd: Option<String>,
    /// Live thread count from `proc_pidinfo(PROC_PIDTASKINFO)`. Sampled on the
    /// slow counter cadence; 0 when unavailable or off-macOS.
    #[serde(default)]
    pub thread_count: u32,
}

impl RawProcessSample {
    pub fn name(&self) -> &str {
        &self.identity.name
    }

    pub fn exe(&self) -> Option<&str> {
        self.identity.exe.as_deref()
    }

    pub fn cmd(&self) -> &[String] {
        &self.identity.cmd
    }

    pub fn user(&self) -> Option<&str> {
        self.identity.user.as_deref()
    }

    /// Build a sample with the given identity and zeroed metrics.
    ///
    /// Intended for tests and fixtures across crates — production samples are
    /// produced by `Collector::collect`. Combine with struct-update syntax
    /// to set the metrics a test cares about:
    ///
    /// ```
    /// use aetower_model::RawProcessSample;
    /// let sample = RawProcessSample {
    ///     cpu_percent: 12.0,
    ///     ..RawProcessSample::synthetic(42, Some(1), "zsh", Some("/bin/zsh"), &["-zsh"])
    /// };
    /// assert_eq!(sample.name(), "zsh");
    /// ```
    pub fn synthetic(
        pid: u32,
        parent_pid: Option<u32>,
        name: &str,
        exe: Option<&str>,
        cmd: &[&str],
    ) -> Self {
        Self {
            pid,
            parent_pid,
            start_time_millis: 0,
            identity: Arc::new(ProcessIdentity {
                name: name.to_owned(),
                exe: exe.map(str::to_owned),
                cmd: cmd.iter().map(|segment| (*segment).to_owned()).collect(),
                user: None,
            }),
            cpu_percent: 0.0,
            memory_bytes: 0,
            memory_physical_footprint_bytes: 0,
            disk_read_bps: 0,
            disk_write_bps: 0,
            wakeups_per_second: 0.0,
            energy_nj_per_s: 0.0,
            cwd: None,
            thread_count: 0,
        }
    }
}

pub fn index_processes(processes: &[RawProcessSample]) -> BTreeMap<u32, &RawProcessSample> {
    processes
        .iter()
        .map(|process| (process.pid, process))
        .collect()
}
