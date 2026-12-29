use std::collections::HashMap;
use std::sync::Arc;

use aetower_model::{
    BatteryHealthSnapshot, BluetoothDeviceBattery, BootSessionSnapshot, CoreKind, CoreLoad,
    DiskHealthSnapshot, NetworkInterfaceSnapshot, ThermalState,
};
use serde::{Deserialize, Serialize};
use sysinfo::{Networks, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind, Users};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CollectorConfig {
    pub full_collection: bool,
    /// Skip expensive per-process extras for the current tick when Aetower is
    /// already under host/runtime pressure. The base process table still
    /// refreshes, but rusage, cwd, memory, storage, and discovery work defer.
    pub defer_expensive_sampling: bool,
}

pub use aetower_model::{ProcessIdentity, RawProcessSample, index_processes};

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawHostSample {
    pub cpu_percent: f32,
    pub memory_used_bytes: u64,
    pub memory_total_bytes: u64,
    pub swap_used_bytes: u64,
    #[serde(default)]
    pub compressed_memory_bytes: u64,
    #[serde(default)]
    pub memory_pagein_bps: u64,
    #[serde(default)]
    pub memory_pageout_bps: u64,
    #[serde(default)]
    pub memory_swapin_bps: u64,
    #[serde(default)]
    pub memory_swapout_bps: u64,
    #[serde(default)]
    pub memory_compression_bps: u64,
    #[serde(default)]
    pub memory_decompression_bps: u64,
    pub disk_read_bps: u64,
    pub disk_write_bps: u64,
    pub network_receive_bps: u64,
    pub network_send_bps: u64,
    #[serde(default)]
    pub wakeups_per_second: f32,
    pub thermal_state: ThermalState,
    pub on_battery: bool,
    pub battery_charge_percent: Option<u8>,
    pub low_power_mode: bool,
    #[serde(default)]
    pub battery_health: Option<BatteryHealthSnapshot>,
    #[serde(default)]
    pub boot_session: Option<BootSessionSnapshot>,
    #[serde(default)]
    pub network_interfaces: Vec<NetworkInterfaceSnapshot>,
    #[serde(default)]
    pub disks: Vec<DiskHealthSnapshot>,
    #[serde(default)]
    pub bluetooth_devices: Vec<BluetoothDeviceBattery>,
    #[serde(default)]
    pub per_core_cpu: Vec<CoreLoad>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawSnapshot {
    pub host: RawHostSample,
    pub processes: Vec<RawProcessSample>,
    #[serde(default)]
    pub self_process: Option<RawProcessSample>,
    #[serde(default)]
    pub timings: CollectorTimings,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CollectorTimings {
    #[serde(default)]
    pub host_refresh_millis: f32,
    #[serde(default)]
    pub process_refresh_millis: f32,
    #[serde(default)]
    pub environment_refresh_millis: f32,
    #[serde(default)]
    pub process_sampling_millis: f32,
    #[serde(default)]
    pub post_process_millis: f32,
    #[serde(default)]
    pub storage_refresh_millis: f32,
    #[serde(default)]
    pub discovery_scan: bool,
    #[serde(default)]
    pub sampled_rusage: bool,
    /// Number of processes covered by the `refresh_processes_specifics` call
    /// this tick. Combined with `process_refresh_millis` this gives a
    /// per-PID cost — the actionable signal when refresh time blows up.
    /// On a discovery scan this is `system.processes().len()` (all of them);
    /// on other ticks it is `known_pids.len()`.
    #[serde(default)]
    pub process_refresh_pid_count: u32,
    /// Whether the per-process `with_memory()` flag was set inside the
    /// `ProcessRefreshKind` for this tick. Memory refresh costs an extra
    /// `task_info` syscall per PID, so a slow tick with this `true` is
    /// shaped differently from a slow tick with this `false`. The latter
    /// usually points at base CPU/disk usage refresh being slow per-call,
    /// not at our cadence choices.
    #[serde(default)]
    pub process_refresh_refreshed_memory: bool,
    /// True when the engine asked the collector to skip expensive sampling for
    /// this tick because recent runtime or host-pressure metrics were elevated.
    #[serde(default)]
    pub deferred_expensive_sampling: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct ProcessCounterSample {
    start_time_millis: u64,
    wakeups: u64,
    energy_nj: u64,
    physical_footprint_bytes: u64,
    disk_read_bytes: u64,
    disk_write_bytes: u64,
    wakeups_per_second: f32,
    energy_nj_per_s: f64,
    thread_count: u32,
    /// When `wakeups`/`energy_nj` were last freshly read. The rusage counters
    /// are sampled on a slow cadence (every `WAKEUPS_SAMPLE_INTERVAL_TICKS`),
    /// so the rate must divide the delta by the real elapsed time since this
    /// baseline, not by a single nominal tick — otherwise a 5-tick sample reads
    /// 5x too high. `None` until the first fresh read.
    counters_sampled_at: Option<std::time::Instant>,
}

// Keep one counter table between ticks. Pruning before sampling makes room for
// new PIDs without retaining departed processes or allocating a second table.
fn prepare_process_counters(
    counters: &mut HashMap<u32, ProcessCounterSample>,
    live_count: usize,
    mut is_live: impl FnMut(u32) -> bool,
) {
    counters.retain(|pid, _| is_live(*pid));
    counters.shrink_to(live_count);
    counters.reserve(live_count.saturating_sub(counters.len()));
}

fn process_counter_slot(
    counters: &mut HashMap<u32, ProcessCounterSample>,
    pid: u32,
    start_time_millis: u64,
) -> (Option<ProcessCounterSample>, &mut ProcessCounterSample) {
    use std::collections::hash_map::Entry;
    match counters.entry(pid) {
        Entry::Occupied(entry) => {
            let slot = entry.into_mut();
            let previous = (slot.start_time_millis == start_time_millis).then_some(*slot);
            (previous, slot)
        }
        Entry::Vacant(entry) => (None, entry.insert(ProcessCounterSample::default())),
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct HostVmRates {
    pagein_bps: u64,
    pageout_bps: u64,
    swapin_bps: u64,
    swapout_bps: u64,
    compression_bps: u64,
    decompression_bps: u64,
}

impl HostVmRates {
    fn between(
        current: platform::HostVmCounters,
        previous: platform::HostVmCounters,
        elapsed_seconds: f64,
    ) -> Self {
        let rate = |current_pages: u64, previous_pages: u64| {
            let bytes = current_pages
                .saturating_sub(previous_pages)
                .saturating_mul(current.page_size_bytes);
            (bytes as f64 / elapsed_seconds.max(0.001)) as u64
        };
        Self {
            pagein_bps: rate(current.pageins, previous.pageins),
            pageout_bps: rate(current.pageouts, previous.pageouts),
            swapin_bps: rate(current.swapins, previous.swapins),
            swapout_bps: rate(current.swapouts, previous.swapouts),
            compression_bps: rate(current.compressions, previous.compressions),
            decompression_bps: rate(current.decompressions, previous.decompressions),
        }
    }
}

#[derive(Debug, Clone)]
struct ProcessIdentitySample {
    start_time_millis: u64,
    identity: Arc<ProcessIdentity>,
}

fn retain_live_process_metadata(
    cwd_cache: &mut HashMap<u32, String>,
    identity_cache: &mut HashMap<u32, ProcessIdentitySample>,
    mut start_time_for_pid: impl FnMut(u32) -> Option<u64>,
) {
    cwd_cache.retain(|pid, _| start_time_for_pid(*pid).is_some());
    identity_cache.retain(|pid, cached| start_time_for_pid(*pid) == Some(cached.start_time_millis));
}

fn cache_cwd_if_changed(cache: &mut HashMap<u32, String>, pid: u32, cwd: &str) {
    if cache.get(&pid).is_none_or(|cached| cached != cwd) {
        cache.insert(pid, cwd.to_owned());
    }
}

#[derive(Debug, Clone, Default)]
struct NetworkInterfaceIdentitySample {
    name: String,
    mac_address: String,
    is_up: bool,
}

const USER_DIRECTORY_INITIAL_REFRESH_TICKS: u8 = 10;
const USER_DIRECTORY_REFRESH_INTERVAL_TICKS: u8 = 120;
const PROCESS_DISCOVERY_INTERVAL_TICKS: u8 = 30;
/// A slower discovery floor that fires even while `defer_expensive_sampling` is
/// on, so a sustained-pressure host (exactly when processes churn — a build, an
/// install) still enumerates new PIDs periodically instead of freezing the
/// process set until pressure abates.
const PROCESS_DISCOVERY_DEFER_FLOOR_TICKS: u8 = 60;
const PROCESS_MEMORY_REFRESH_INTERVAL_TICKS: u8 = 5;
/// Fixed collector cadence in seconds — the engine drives `Collector::collect()`
/// on this interval, so deltas reported by `sysinfo` can be divided by it to
/// convert bytes-per-tick into bytes-per-second.
const TICK_SECONDS: f32 = 2.0;
/// Disk SMART data barely changes — `PERCENTAGE_USED` typically ticks up once
/// every few days on a normal workload, and `POWER_ON_HOURS` by one every
/// hour. Shelling out to `diskutil` is not free (spawns a subprocess, reads
/// plist, parses it), so refresh every ~2 minutes is plenty fresh for a
/// health dashboard without burning CPU on something the user cannot act on
/// in real time.
const DISK_REFRESH_INTERVAL_TICKS: u8 = 60;
/// Bluetooth battery percent changes on the order of hours under light use.
/// Refresh every ~30 seconds so the user sees "just connected" devices
/// populate quickly without hammering `ioreg`.
const BLUETOOTH_REFRESH_INTERVAL_TICKS: u8 = 15;
/// How often per-process wakeups/energy/physical-footprint are sampled via
/// `proc_pid_rusage`. Sampling every tick issues one syscall per known PID
/// every 2 s, which dominates collector CPU on hosts with many processes.
/// These counters change slowly and are not actionable in real time, so we
/// sample on the same ~10 s cadence as the memory refresh — the two already
/// share the `sample_rusage` branch below, so aligning them means rusage is
/// effectively free on the ticks in between. New PIDs are always sampled
/// immediately regardless of this interval.
const WAKEUPS_SAMPLE_INTERVAL_TICKS: u8 = 5;

pub struct Collector {
    config: CollectorConfig,
    system: System,
    networks: Networks,
    self_pid: u32,
    process_metadata_tick: u8,
    host_environment_refresh_tick: u8,
    cached_host_environment: HostEnvironment,
    users: Users,
    user_directory_refresh_tick: u8,
    previous_process_counters: HashMap<u32, ProcessCounterSample>,
    process_identity_cache: HashMap<u32, ProcessIdentitySample>,
    known_pids: Vec<sysinfo::Pid>,
    cwd_cache: HashMap<u32, String>,
    wakeups_sample_tick: u8,
    cached_network_interfaces: Vec<NetworkInterfaceIdentitySample>,
    cached_disks: Vec<DiskHealthSnapshot>,
    disk_refresh_tick: u8,
    cached_bluetooth_devices: Vec<BluetoothDeviceBattery>,
    bluetooth_refresh_tick: u8,
    /// True until the first `collect()` call completes. `sysinfo`'s
    /// `received()` / `transmitted()` on the first refresh after the
    /// `Collector` is constructed represents the delta between
    /// `Networks::new_with_refreshed_list()` and whatever time has
    /// elapsed before the engine calls `collect()` — which is neither
    /// a full tick nor a predictable interval, so dividing by
    /// `TICK_SECONDS` gives a misleading rate that is typically under-
    /// or over-reported by a factor of two or more. Seeding the per-
    /// interface rates to zero on the first tick ensures the UI never
    /// shows a misleading initial burst and only displays real rates
    /// once the tick cadence has stabilised.
    first_network_tick: bool,
    /// Wall-clock instant of the previous `collect()`, so per-second rates
    /// (disk, network) divide byte deltas by the REAL interval instead of a
    /// nominal `TICK_SECONDS`. The cadence is adaptive (2s active, 5s idle, 8s
    /// low-power), so dividing by a constant over-reported throughput 2.5-4x.
    last_collect_at: Option<std::time::Instant>,
    /// Cumulative per-core CPU ticks from the previous sample, used to derive
    /// per-core load deltas. Empty until the first `host_processor_info` call.
    previous_core_ticks: Vec<platform::CoreTicks>,
    /// Cumulative host VM counters from the previous tick. Deltas reveal live
    /// paging/compressor churn; absolute swap allocation cannot do that.
    previous_vm_counters: Option<platform::HostVmCounters>,
    /// Cached (performance, efficiency) logical-core counts from sysctl. `(0,0)`
    /// when unavailable (Intel) — cores are then reported as `Unknown`.
    core_perflevels: Option<(usize, usize)>,
}

impl Collector {
    pub fn new() -> Self {
        let mut system = System::new();
        system.refresh_all();
        let mut networks = Networks::new_with_refreshed_list();
        networks.refresh(true);
        Self {
            config: CollectorConfig::default(),
            system,
            networks,
            self_pid: std::process::id(),
            process_metadata_tick: 0,
            host_environment_refresh_tick: 0,
            cached_host_environment: HostEnvironment::default(),
            users: Users::new(),
            user_directory_refresh_tick: 0,
            previous_process_counters: HashMap::new(),
            process_identity_cache: HashMap::new(),
            known_pids: Vec::new(),
            cwd_cache: HashMap::new(),
            wakeups_sample_tick: 0,
            cached_network_interfaces: Vec::new(),
            cached_disks: Vec::new(),
            disk_refresh_tick: 0,
            cached_bluetooth_devices: Vec::new(),
            bluetooth_refresh_tick: 0,
            first_network_tick: true,
            last_collect_at: None,
            previous_core_ticks: Vec::new(),
            previous_vm_counters: None,
            core_perflevels: None,
        }
    }

    /// Sample per-logical-core CPU load from `host_processor_info`, deriving the
    /// per-core percentage from tick deltas against the previous sample and
    /// classifying each core performance/efficiency (best-effort).
    fn sample_per_core_cpu(&mut self) -> Vec<CoreLoad> {
        let current = platform::per_core_ticks();
        if current.is_empty() {
            return Vec::new();
        }
        if self.core_perflevels.is_none() {
            self.core_perflevels = Some(platform::core_perflevel_counts());
        }
        let (performance, efficiency) = self.core_perflevels.unwrap_or((0, 0));
        let previous = std::mem::take(&mut self.previous_core_ticks);
        let mut cores = Vec::with_capacity(current.len());
        for (index, ticks) in current.iter().enumerate() {
            let percent = previous
                .get(index)
                .map(|prev| ticks.busy_percent_since(prev))
                .unwrap_or(0.0);
            cores.push(CoreLoad {
                index: index as u32,
                percent,
                kind: classify_core(index, current.len(), performance, efficiency),
            });
        }
        self.previous_core_ticks = current;
        cores
    }

    pub fn configure(&mut self, config: CollectorConfig) {
        self.config = config;
    }

    pub fn collect(&mut self) -> RawSnapshot {
        let host_refresh_started = std::time::Instant::now();
        // Real elapsed since the previous collect, for all per-second rates.
        // First tick (no baseline) falls back to the nominal tick; a clamp
        // guards against a zero/negative interval producing an infinite rate.
        let elapsed_seconds = self
            .last_collect_at
            .map(|prev| host_refresh_started.duration_since(prev).as_secs_f64())
            .filter(|seconds| *seconds > 0.0)
            .unwrap_or(TICK_SECONDS as f64)
            .max(0.001);
        self.last_collect_at = Some(host_refresh_started);
        self.system.refresh_cpu_all();
        self.system.refresh_memory();
        self.networks.refresh(true);
        let host_refresh_millis = host_refresh_started.elapsed().as_secs_f64() * 1000.0;
        // Separate process discovery from memory refresh. Enumerating the full
        // process table is the expensive step, so do it on a much slower
        // cadence while still refreshing memory on known PIDs regularly.
        let full_collection = self.config.full_collection && !self.config.defer_expensive_sampling;
        let discovery_scan = full_collection
            || self.known_pids.is_empty()
            || (!self.config.defer_expensive_sampling
                && self
                    .process_metadata_tick
                    .is_multiple_of(PROCESS_DISCOVERY_INTERVAL_TICKS))
            || self
                .process_metadata_tick
                .is_multiple_of(PROCESS_DISCOVERY_DEFER_FLOOR_TICKS);
        let refresh_memory = full_collection
            || (!self.config.defer_expensive_sampling
                && (discovery_scan
                    || self
                        .process_metadata_tick
                        .is_multiple_of(PROCESS_MEMORY_REFRESH_INTERVAL_TICKS)));
        let process_refresh_started = std::time::Instant::now();
        // `process_refresh_pid_count` records how many PIDs `sysinfo` walked
        // this tick — captured before the discovery branch refreshes
        // `known_pids`, so on a discovery tick we report the post-scan
        // population (which is what was actually iterated) and on other
        // ticks we report `known_pids` exactly. Pairs with
        // `process_refresh_millis` to compute per-PID cost.
        let process_refresh_refreshed_memory = discovery_scan || refresh_memory;
        let process_refresh_pid_count: u32 = if discovery_scan {
            self.system.refresh_processes_specifics(
                ProcessesToUpdate::All,
                true,
                process_refresh_kind(true, true),
            );
            self.known_pids = self.system.processes().keys().copied().collect();
            self.known_pids.len().try_into().unwrap_or(u32::MAX)
        } else {
            self.system.refresh_processes_specifics(
                ProcessesToUpdate::Some(&self.known_pids),
                false,
                process_refresh_kind(false, refresh_memory),
            );
            self.known_pids.len().try_into().unwrap_or(u32::MAX)
        };
        let process_refresh_millis = process_refresh_started.elapsed().as_secs_f64() * 1000.0;
        self.process_metadata_tick = self.process_metadata_tick.wrapping_add(1);
        self.user_directory_refresh_tick = self.user_directory_refresh_tick.wrapping_add(1);
        let refresh_host_environment = self.host_environment_refresh_tick == 0;
        let environment_refresh_started = std::time::Instant::now();
        if refresh_host_environment {
            self.cached_host_environment = read_environment();
        }
        self.host_environment_refresh_tick = (self.host_environment_refresh_tick + 1) % 5;

        // Per-interface metadata is currently not surfaced in the hot UI path,
        // so keep it on the low-frequency host-environment cadence instead of
        // rebuilding MAC/IP-derived rows every collection tick.
        if full_collection || refresh_host_environment {
            self.cached_network_interfaces = collect_network_interface_metadata(&self.networks);
        }
        let environment_refresh_millis =
            environment_refresh_started.elapsed().as_secs_f64() * 1000.0;

        // Disk SMART data is sampled on an even slower cadence: shelling out
        // to `diskutil` is the main cost, and the values change over hours
        // not seconds. Tick 0 seeds the cache; subsequent ticks rotate the
        // counter and refresh only when it lands back on 0.
        let refresh_disks = !self.config.defer_expensive_sampling
            && (self.cached_disks.is_empty() || full_collection || self.disk_refresh_tick == 0);
        if refresh_disks {
            self.cached_disks = platform::sample_disks();
        }
        self.disk_refresh_tick = (self.disk_refresh_tick + 1) % DISK_REFRESH_INTERVAL_TICKS;

        // Bluetooth peripheral battery is on its own cadence — fast enough
        // that "just connected" devices show up within half a minute, slow
        // enough that we're not invoking `ioreg` every tick.
        let storage_refresh_started = std::time::Instant::now();
        let refresh_bluetooth = !self.config.defer_expensive_sampling
            && (self.cached_bluetooth_devices.is_empty()
                || full_collection
                || self.bluetooth_refresh_tick == 0);
        if refresh_bluetooth {
            self.cached_bluetooth_devices = platform::sample_bluetooth_devices();
        }
        self.bluetooth_refresh_tick =
            (self.bluetooth_refresh_tick + 1) % BLUETOOTH_REFRESH_INTERVAL_TICKS;
        let storage_refresh_millis = storage_refresh_started.elapsed().as_secs_f64() * 1000.0;

        let network_interfaces = build_network_interface_snapshots(
            &self.networks,
            &self.cached_network_interfaces,
            self.first_network_tick,
            elapsed_seconds,
        );
        let network_first_tick = self.first_network_tick;
        self.first_network_tick = false;

        let metadata_refresh = full_collection || self.process_metadata_tick == 1 || discovery_scan;
        // The periodic wakeups/energy sample is already throttled to the slow
        // ~10s cadence (one `proc_pid_rusage` per PID per interval), so it stays
        // cheap even under pressure. Gating this heartbeat behind
        // `defer_expensive_sampling` collapsed it to "never" whenever the
        // collector deferred (which a busy host does routinely), leaving wakeups
        // and energy stuck at 0. Keep the heartbeat regardless of deferral;
        // deferral still suppresses the per-tick `full_collection` sampling path.
        let sample_wakeups = full_collection
            || self
                .wakeups_sample_tick
                .is_multiple_of(WAKEUPS_SAMPLE_INTERVAL_TICKS);
        self.wakeups_sample_tick = self.wakeups_sample_tick.wrapping_add(1);
        let mut user_directory_refreshed = !self.config.defer_expensive_sampling
            && self.should_refresh_user_directory(discovery_scan);
        if user_directory_refreshed {
            self.users.refresh();
        }

        let process_sampling_started = std::time::Instant::now();
        let process_table = self.system.processes();
        prepare_process_counters(
            &mut self.previous_process_counters,
            process_table.len(),
            |pid| process_table.contains_key(&sysinfo::Pid::from_u32(pid)),
        );
        let all_processes: Vec<_> = self
            .system
            .processes()
            .values()
            .map(|process| {
                let pid = process.pid().as_u32();
                let start_time_millis = process.start_time().saturating_mul(1_000);
                let (previous, counter_slot) = process_counter_slot(
                    &mut self.previous_process_counters,
                    pid,
                    start_time_millis,
                );
                // Wakeups and energy come from the same syscall
                // (`proc_pid_rusage`). We sample them on the same slow cadence
                // (every `WAKEUPS_SAMPLE_INTERVAL_TICKS` ticks, ~10 s) to avoid
                // a per-process syscall on every tick, but always read the
                // counters for new PIDs so they show data immediately.
                let sample_rusage = sample_wakeups
                    || refresh_memory
                    || (previous.is_none() && !self.config.defer_expensive_sampling);
                // Track whether we actually got a fresh reading this tick, so a
                // FAILED read (e.g. EPERM on a root process) carries the prior
                // baseline rather than resetting it — otherwise the next
                // successful read divides by a short interval and spikes.
                let mut rusage_read_ok = false;
                let (wakeups, energy_nj, physical_footprint_bytes) = if sample_rusage {
                    match platform::process_counters(pid) {
                        Some(counters) => {
                            rusage_read_ok = true;
                            (
                                counters.wakeups,
                                counters.energy_nj,
                                counters.physical_footprint_bytes,
                            )
                        }
                        None => (
                            previous.map(|prev| prev.wakeups).unwrap_or(0),
                            previous.map(|prev| prev.energy_nj).unwrap_or(0),
                            previous
                                .map(|prev| prev.physical_footprint_bytes)
                                .unwrap_or(0),
                        ),
                    }
                } else {
                    (
                        previous.map(|prev| prev.wakeups).unwrap_or(0),
                        previous.map(|prev| prev.energy_nj).unwrap_or(0),
                        previous
                            .map(|prev| prev.physical_footprint_bytes)
                            .unwrap_or(0),
                    )
                };
                // Thread count comes from a separate `proc_pidinfo` call, so we
                // gate it on the same slow cadence as the rusage counters.
                let thread_count = if sample_rusage {
                    platform::process_thread_count(pid)
                        .unwrap_or_else(|| previous.map(|prev| prev.thread_count).unwrap_or(0))
                } else {
                    previous.map(|prev| prev.thread_count).unwrap_or(0)
                };
                // Use the cumulative byte counters; subtracting the previous
                // tick's cumulative value below yields a true per-tick delta.
                // (`read_bytes` is itself only the delta since the last refresh,
                // so differencing it double-counted and collapsed steady I/O to ~0.)
                let disk_read_total = process.disk_usage().total_read_bytes;
                let disk_write_total = process.disk_usage().total_written_bytes;

                let tick_seconds = TICK_SECONDS;
                // Wakeups/energy are cumulative counters sampled on a slow
                // cadence, so their rate is the delta divided by the REAL time
                // since the last fresh read (`counters_sampled_at`), not by one
                // nominal tick — a 5-tick sample otherwise reads 5x too high.
                // On ticks with no fresh read we carry the last computed rate.
                let (wakeups_per_second, energy_nj_per_s, counters_sampled_at): (
                    f32,
                    f64,
                    Option<std::time::Instant>,
                ) = match previous {
                    // No fresh reading this tick (not sampled, or the read
                    // failed): carry the last rate AND the last baseline time.
                    Some(prev) if !rusage_read_ok => (
                        prev.wakeups_per_second,
                        prev.energy_nj_per_s,
                        prev.counters_sampled_at,
                    ),
                    Some(prev) => {
                        let elapsed = prev
                            .counters_sampled_at
                            .map(|t| process_sampling_started.duration_since(t).as_secs_f64())
                            .filter(|seconds| *seconds > 0.0)
                            .unwrap_or(tick_seconds as f64);
                        let w = (wakeups.saturating_sub(prev.wakeups) as f64 / elapsed) as f32;
                        let e = energy_nj.saturating_sub(prev.energy_nj) as f64 / elapsed;
                        (w, e, Some(process_sampling_started))
                    }
                    // First sighting: only establish a baseline once we have a
                    // genuine reading, so a new PID whose first read fails does
                    // not anchor to a zero counter.
                    None if rusage_read_ok => (0.0, 0.0, Some(process_sampling_started)),
                    None => (0.0, 0.0, None),
                };
                // Disk I/O is refreshed every tick, so the delta spans the real
                // inter-collect interval; divide by it for a true per-second
                // rate (first tick has no baseline -> 0).
                let disk_read_delta = previous
                    .map(|prev| disk_read_total.saturating_sub(prev.disk_read_bytes))
                    .unwrap_or(0);
                let disk_write_delta = previous
                    .map(|prev| disk_write_total.saturating_sub(prev.disk_write_bytes))
                    .unwrap_or(0);
                let disk_read_bps = (disk_read_delta as f64 / elapsed_seconds) as u64;
                let disk_write_bps = (disk_write_delta as f64 / elapsed_seconds) as u64;

                *counter_slot = ProcessCounterSample {
                    start_time_millis,
                    wakeups,
                    energy_nj,
                    physical_footprint_bytes,
                    disk_read_bytes: disk_read_total,
                    disk_write_bytes: disk_write_total,
                    wakeups_per_second,
                    energy_nj_per_s,
                    thread_count,
                    counters_sampled_at,
                };

                let identity = match self.process_identity_cache.get(&pid) {
                    Some(cached)
                        if cached.start_time_millis == start_time_millis && !metadata_refresh =>
                    {
                        // Cache hit: bump the refcount, no string clones.
                        Arc::clone(&cached.identity)
                    }
                    _ => {
                        let identity = Arc::new(ProcessIdentity {
                            name: process.name().to_string_lossy().into_owned(),
                            exe: process.exe().and_then(path_to_string),
                            cmd: process
                                .cmd()
                                .iter()
                                .map(|segment| segment.to_string_lossy().into_owned())
                                .collect(),
                            user: process.user_id().and_then(|uid| {
                                if let Some(user) = self.users.get_user_by_id(uid) {
                                    return Some(user.name().to_owned());
                                }
                                if !user_directory_refreshed {
                                    self.users.refresh();
                                    user_directory_refreshed = true;
                                    return self
                                        .users
                                        .get_user_by_id(uid)
                                        .map(|u| u.name().to_owned());
                                }
                                None
                            }),
                        });
                        self.process_identity_cache.insert(
                            pid,
                            ProcessIdentitySample {
                                start_time_millis,
                                identity: Arc::clone(&identity),
                            },
                        );
                        identity
                    }
                };

                RawProcessSample {
                    pid,
                    parent_pid: process.parent().map(|parent| parent.as_u32()),
                    start_time_millis,
                    identity,
                    cpu_percent: process.cpu_usage(),
                    memory_bytes: process.memory(),
                    memory_physical_footprint_bytes: physical_footprint_bytes,
                    disk_read_bps,
                    disk_write_bps,
                    wakeups_per_second,
                    energy_nj_per_s,
                    cwd: if !self.config.defer_expensive_sampling
                        && (full_collection || self.process_metadata_tick.is_multiple_of(2))
                    {
                        // Only probe new PIDs; return cached cwd for known ones.
                        let is_new = previous.is_none();
                        if is_new {
                            platform::process_cwd(pid)
                        } else {
                            self.cwd_cache.get(&pid).cloned()
                        }
                    } else {
                        self.cwd_cache.get(&pid).cloned()
                    },
                    thread_count,
                }
            })
            .collect();
        let process_sampling_millis = process_sampling_started.elapsed().as_secs_f64() * 1000.0;

        // Update CWD cache: insert fresh values, prune dead PIDs.
        if !self.config.defer_expensive_sampling
            && (full_collection || self.process_metadata_tick.is_multiple_of(2))
        {
            // sysinfo already indexes the exact process set mapped above.
            // Reuse it instead of allocating an alive set and scanning every
            // process for every identity (quadratic on large process tables).
            let process_table = self.system.processes();
            retain_live_process_metadata(
                &mut self.cwd_cache,
                &mut self.process_identity_cache,
                |pid| {
                    process_table
                        .get(&sysinfo::Pid::from_u32(pid))
                        .map(|process| process.start_time().saturating_mul(1_000))
                },
            );
            for process in &all_processes {
                if let Some(ref cwd) = process.cwd {
                    cache_cwd_if_changed(&mut self.cwd_cache, process.pid, cwd);
                }
            }
        }
        let (self_processes, processes): (Vec<_>, Vec<_>) = all_processes
            .into_iter()
            .partition(|process| process.pid == self.self_pid);
        let self_process = self_processes.into_iter().next();

        let post_process_started = std::time::Instant::now();
        // Per-process disk fields are already per-second rates (divided by the
        // real elapsed interval at the source), so the host rate is a plain sum.
        let host_disk_read_bps = processes.iter().fold(0u64, |total, process| {
            total.saturating_add(process.disk_read_bps)
        });
        let host_disk_write_bps = processes.iter().fold(0u64, |total, process| {
            total.saturating_add(process.disk_write_bps)
        });
        // Host network throughput: sum the per-interface byte deltas (each is
        // bytes since the last refresh = one collect interval) and divide by the
        // REAL elapsed interval, not a nominal tick. Computed directly from
        // `self.networks` rather than the per-interface snapshots, which stay
        // empty until interface metadata is first cached. Zero on the first tick.
        let (host_network_receive_bps, host_network_send_bps): (u64, u64) = if network_first_tick {
            (0, 0)
        } else {
            let received: u64 = self.networks.values().map(|data| data.received()).sum();
            let transmitted: u64 = self.networks.values().map(|data| data.transmitted()).sum();
            (
                (received as f64 / elapsed_seconds) as u64,
                (transmitted as f64 / elapsed_seconds) as u64,
            )
        };

        let current_vm_counters = platform::memory_counters();
        let vm_rates = current_vm_counters
            .zip(self.previous_vm_counters)
            .map(|(current, previous)| HostVmRates::between(current, previous, elapsed_seconds))
            .unwrap_or_default();
        if current_vm_counters.is_some() {
            self.previous_vm_counters = current_vm_counters;
        }
        let compressed_memory_bytes = current_vm_counters
            .map(|sample| sample.compressed_memory_bytes)
            .unwrap_or(0);
        let host_wakeups_per_second = processes
            .iter()
            .fold(0.0f32, |total, process| total + process.wakeups_per_second);
        let per_core_cpu = self.sample_per_core_cpu();

        let host = RawHostSample {
            cpu_percent: self.system.global_cpu_usage(),
            memory_used_bytes: self.system.used_memory(),
            memory_total_bytes: self.system.total_memory(),
            swap_used_bytes: self.system.used_swap(),
            compressed_memory_bytes,
            memory_pagein_bps: vm_rates.pagein_bps,
            memory_pageout_bps: vm_rates.pageout_bps,
            memory_swapin_bps: vm_rates.swapin_bps,
            memory_swapout_bps: vm_rates.swapout_bps,
            memory_compression_bps: vm_rates.compression_bps,
            memory_decompression_bps: vm_rates.decompression_bps,
            disk_read_bps: host_disk_read_bps,
            disk_write_bps: host_disk_write_bps,
            network_receive_bps: host_network_receive_bps,
            network_send_bps: host_network_send_bps,
            wakeups_per_second: host_wakeups_per_second,
            thermal_state: self.cached_host_environment.thermal_state,
            on_battery: self.cached_host_environment.on_battery,
            battery_charge_percent: self.cached_host_environment.battery_charge_percent,
            low_power_mode: self.cached_host_environment.low_power_mode,
            battery_health: self.cached_host_environment.battery_health.clone(),
            boot_session: self.cached_host_environment.boot_session.clone(),
            network_interfaces,
            disks: self.cached_disks.clone(),
            bluetooth_devices: self.cached_bluetooth_devices.clone(),
            per_core_cpu,
        };
        let post_process_millis = post_process_started.elapsed().as_secs_f64() * 1000.0;

        RawSnapshot {
            host,
            processes,
            self_process,
            timings: CollectorTimings {
                host_refresh_millis: host_refresh_millis as f32,
                process_refresh_millis: process_refresh_millis as f32,
                environment_refresh_millis: environment_refresh_millis as f32,
                process_sampling_millis: process_sampling_millis as f32,
                post_process_millis: post_process_millis as f32,
                storage_refresh_millis: storage_refresh_millis as f32,
                discovery_scan,
                sampled_rusage: sample_wakeups || refresh_memory,
                process_refresh_pid_count,
                process_refresh_refreshed_memory,
                deferred_expensive_sampling: self.config.defer_expensive_sampling,
            },
        }
    }
}

fn collect_network_interface_metadata(networks: &Networks) -> Vec<NetworkInterfaceIdentitySample> {
    let mut identities = Vec::with_capacity(networks.iter().size_hint().0);
    for (name, data) in networks {
        let mac = data.mac_address();
        identities.push(NetworkInterfaceIdentitySample {
            name: name.clone(),
            mac_address: if mac.is_unspecified() {
                String::new()
            } else {
                mac.to_string()
            },
            is_up: !data.ip_networks().is_empty(),
        });
    }
    identities.sort_by(|left, right| left.name.cmp(&right.name));
    identities
}

fn build_network_interface_snapshots(
    networks: &Networks,
    cached_metadata: &[NetworkInterfaceIdentitySample],
    first_tick: bool,
    elapsed_seconds: f64,
) -> Vec<NetworkInterfaceSnapshot> {
    if cached_metadata.is_empty() {
        return Vec::new();
    }

    // On the first collector tick, `sysinfo`'s `received()` /
    // `transmitted()` return the delta between `Networks::new_with_
    // refreshed_list()` and whatever unknown interval has elapsed
    // before `collect()` was called, so the rate would be arbitrary.
    // Zero all rates on the first tick so the UI does not flash a
    // misleading initial burst; subsequent ticks divide by the real
    // elapsed interval (the cadence is adaptive, not a fixed 2 s).

    cached_metadata
        .iter()
        .map(|metadata| {
            let (receive_bps, send_bps) = if first_tick {
                (0, 0)
            } else {
                networks
                    .get(metadata.name.as_str())
                    .map(|data| {
                        (
                            (data.received() as f64 / elapsed_seconds) as u64,
                            (data.transmitted() as f64 / elapsed_seconds) as u64,
                        )
                    })
                    .unwrap_or((0, 0))
            };
            NetworkInterfaceSnapshot {
                name: metadata.name.clone(),
                mac_address: metadata.mac_address.clone(),
                receive_bps,
                send_bps,
                is_up: metadata.is_up,
            }
        })
        .collect()
}

impl Default for Collector {
    fn default() -> Self {
        Self::new()
    }
}

impl Collector {
    fn should_refresh_user_directory(&self, full_scan: bool) -> bool {
        if self.config.full_collection && !self.config.defer_expensive_sampling {
            return full_scan;
        }
        if !full_scan {
            return false;
        }

        if self.users.list().is_empty() {
            return self.user_directory_refresh_tick >= USER_DIRECTORY_INITIAL_REFRESH_TICKS;
        }

        self.user_directory_refresh_tick
            .is_multiple_of(USER_DIRECTORY_REFRESH_INTERVAL_TICKS)
    }
}

fn process_refresh_kind(discovery_scan: bool, refresh_memory: bool) -> ProcessRefreshKind {
    let mut kind = ProcessRefreshKind::nothing().with_cpu().with_disk_usage();
    if refresh_memory {
        kind = kind.with_memory();
    }
    if discovery_scan {
        kind = kind
            .with_user(UpdateKind::OnlyIfNotSet)
            .with_cmd(UpdateKind::OnlyIfNotSet)
            .with_exe(UpdateKind::OnlyIfNotSet);
    }
    kind
}

fn path_to_string(path: &std::path::Path) -> Option<String> {
    if path.as_os_str().is_empty() {
        None
    } else {
        Some(path.to_string_lossy().into_owned())
    }
}

#[derive(Debug, Clone, Default)]
pub struct HostEnvironment {
    pub thermal_state: ThermalState,
    pub on_battery: bool,
    pub battery_charge_percent: Option<u8>,
    pub low_power_mode: bool,
    pub battery_health: Option<BatteryHealthSnapshot>,
    pub boot_session: Option<BootSessionSnapshot>,
}

pub fn read_environment() -> HostEnvironment {
    platform::read_environment()
}

/// Classify a logical core performance/efficiency. Apple Silicon's
/// `host_processor_info` reports efficiency cores first, then performance cores
/// (best-effort heuristic; `Unknown` when perflevel counts are unavailable or
/// don't sum to the core total — e.g. Intel).
fn classify_core(index: usize, total: usize, performance: usize, efficiency: usize) -> CoreKind {
    if performance + efficiency != total || (performance == 0 && efficiency == 0) {
        return CoreKind::Unknown;
    }
    if index < efficiency {
        CoreKind::Efficiency
    } else {
        CoreKind::Performance
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use aetower_model::{
        BatteryCondition, BatteryHealthSnapshot, BluetoothDeviceBattery, BootSessionSnapshot,
        DiskHealthSnapshot, DiskHealthStatus, ThermalState,
    };
    use std::{
        ffi::{CStr, c_char, c_void},
        mem, ptr,
        time::SystemTime,
    };

    use core_foundation_sys::{
        array::{CFArrayGetCount, CFArrayGetValueAtIndex, CFArrayRef},
        base::{CFGetTypeID, CFRelease, CFTypeRef, kCFAllocatorDefault},
        dictionary::{CFDictionaryGetValueIfPresent, CFDictionaryRef, CFMutableDictionaryRef},
        number::{
            CFBooleanGetTypeID, CFBooleanGetValue, CFNumberGetTypeID, CFNumberGetValue,
            kCFNumberSInt32Type,
        },
        string::{
            CFStringCreateWithCString, CFStringGetCString, CFStringGetTypeID, CFStringRef,
            kCFStringEncodingUTF8,
        },
    };

    use super::HostEnvironment;

    const K_IO_PM_AC_POWER_KEY: &str = "AC Power";
    const K_IOPS_CURRENT_CAPACITY_KEY: &str = "Current Capacity";
    const K_IOPS_MAX_CAPACITY_KEY: &str = "Max Capacity";
    const K_IOPS_IS_PRESENT_KEY: &str = "Is Present";
    // Extended battery-health keys exposed by IOPSGetPowerSourceDescription.
    // These are the same keys Apple's System Information reads to render the
    // Battery pane, so they're reasonably stable across macOS versions.
    const K_IOPS_CYCLE_COUNT_KEY: &str = "Cycle Count";
    const K_IOPS_DESIGN_CAPACITY_KEY: &str = "DesignCapacity";
    const K_IOPS_BATTERY_HEALTH_KEY: &str = "BatteryHealth";
    const K_IOPS_TEMPERATURE_KEY: &str = "Temperature";

    type KernReturn = i32;
    type IoObject = u32;
    type IoIterator = IoObject;
    type IoRegistryEntry = IoObject;
    type MachPort = u32;

    #[link(name = "Foundation", kind = "framework")]
    unsafe extern "C" {}

    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IOPSCopyPowerSourcesInfo() -> CFTypeRef;
        fn IOPSCopyPowerSourcesList(blob: CFTypeRef) -> CFArrayRef;
        fn IOPSGetPowerSourceDescription(blob: CFTypeRef, ps: CFTypeRef) -> CFDictionaryRef;
        fn IOPSGetProvidingPowerSourceType(snapshot: CFTypeRef) -> CFStringRef;
        fn mach_host_self() -> MachPort;
        fn mach_port_deallocate(task: MachPort, name: MachPort) -> KernReturn;
        fn host_page_size(host: MachPort, page_size: *mut usize) -> KernReturn;
        fn host_statistics64(
            host: u32,
            flavor: i32,
            host_info_out: *mut i32,
            host_info_out_cnt: *mut u32,
        ) -> i32;
        fn host_processor_info(
            host: u32,
            flavor: i32,
            out_processor_count: *mut u32,
            out_processor_info: *mut *mut i32,
            out_processor_info_cnt: *mut u32,
        ) -> i32;
        fn vm_deallocate(target_task: u32, address: usize, size: usize) -> i32;
        static mach_task_self_: u32;
        fn sysctlbyname(
            name: *const c_char,
            oldp: *mut c_void,
            oldlenp: *mut usize,
            newp: *mut c_void,
            newlen: usize,
        ) -> i32;
        fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut c_void) -> i32;
        fn proc_pidinfo(
            pid: i32,
            flavor: i32,
            arg: u64,
            buffer: *mut c_void,
            buffersize: i32,
        ) -> i32;
        fn IOServiceMatching(name: *const c_char) -> CFMutableDictionaryRef;
        fn IOServiceGetMatchingServices(
            master_port: MachPort,
            matching: CFMutableDictionaryRef,
            existing: *mut IoIterator,
        ) -> KernReturn;
        fn IOIteratorNext(iterator: IoIterator) -> IoObject;
        fn IOObjectRelease(object: IoObject) -> KernReturn;
        fn IORegistryEntryCreateCFProperties(
            entry: IoRegistryEntry,
            properties: *mut CFMutableDictionaryRef,
            allocator: *const c_void,
            options: u32,
        ) -> KernReturn;
        fn IORegistryEntryGetName(entry: IoRegistryEntry, name: *mut c_char) -> KernReturn;
    }

    #[link(name = "objc")]
    unsafe extern "C" {
        fn objc_getClass(name: *const c_char) -> *mut c_void;
        fn sel_registerName(name: *const c_char) -> *mut c_void;
        fn objc_msgSend();
    }

    pub fn read_environment() -> HostEnvironment {
        let thermal_state = thermal_state();
        let low_power_mode = low_power_mode_enabled();
        let power = power_state();
        let boot_session = boot_session();

        HostEnvironment {
            thermal_state,
            on_battery: power.on_battery,
            battery_charge_percent: power.charge_percent,
            low_power_mode,
            battery_health: power.health,
            boot_session,
        }
    }

    fn boot_session() -> Option<BootSessionSnapshot> {
        let boot_id = sysctl_string("kern.bootsessionuuid");
        let boot_time_millis = sysctl_timeval_millis("kern.boottime");
        let host_uptime_millis = boot_time_millis.and_then(|boot_time| {
            let now = SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .ok()?;
            let now_millis = now.as_millis().min(u128::from(u64::MAX)) as u64;
            Some(now_millis.saturating_sub(boot_time))
        });
        if boot_id.is_none() && boot_time_millis.is_none() && host_uptime_millis.is_none() {
            return None;
        }

        Some(BootSessionSnapshot {
            boot_id,
            boot_time_millis,
            host_uptime_millis,
            previous_shutdown: None,
        })
    }

    fn sysctl_string(name: &str) -> Option<String> {
        let name = std::ffi::CString::new(name).ok()?;
        // SAFETY: Both read-only calls borrow the live NUL-terminated name.
        // The size query supplies the byte capacity of the second call's unique buffer.
        unsafe {
            let mut size = 0usize;
            if sysctlbyname(
                name.as_ptr(),
                ptr::null_mut(),
                &mut size as *mut usize,
                ptr::null_mut(),
                0,
            ) != 0
                || size == 0
            {
                return None;
            }
            let mut buffer = vec![0u8; size];
            if sysctlbyname(
                name.as_ptr(),
                buffer.as_mut_ptr().cast::<c_void>(),
                &mut size as *mut usize,
                ptr::null_mut(),
                0,
            ) != 0
            {
                return None;
            }
            buffer.truncate(size);
            let end = buffer
                .iter()
                .position(|byte| *byte == 0)
                .unwrap_or(buffer.len());
            String::from_utf8(buffer[..end].to_vec())
                .ok()
                .filter(|value| !value.is_empty())
        }
    }

    #[repr(C)]
    struct Timeval {
        tv_sec: i64,
        tv_usec: i32,
    }

    fn sysctl_timeval_millis(name: &str) -> Option<u64> {
        let name = std::ffi::CString::new(name).ok()?;
        // SAFETY: kern.boottime writes Darwin's repr(C) timeval into our
        // exclusive, size-limited output. The name lives through the call.
        unsafe {
            let mut value = Timeval {
                tv_sec: 0,
                tv_usec: 0,
            };
            let mut size = mem::size_of::<Timeval>();
            if sysctlbyname(
                name.as_ptr(),
                &mut value as *mut Timeval as *mut c_void,
                &mut size as *mut usize,
                ptr::null_mut(),
                0,
            ) != 0
                || size != mem::size_of::<Timeval>()
            {
                return None;
            }
            let seconds = u64::try_from(value.tv_sec).ok()?;
            let micros = u64::try_from(value.tv_usec).ok()?;
            Some(seconds.saturating_mul(1_000).saturating_add(micros / 1_000))
        }
    }

    /// Composite result of one IOPS power-sources read. Split out so callers
    /// can treat on/off-battery, current charge, and long-lived health
    /// metrics independently.
    struct PowerState {
        on_battery: bool,
        charge_percent: Option<u8>,
        health: Option<BatteryHealthSnapshot>,
    }

    /// Counters extracted from a single `proc_pid_rusage` call.
    ///
    /// Both fields come from the same syscall buffer — the energy
    /// counter is "free" once we upgrade V2 → V4 because the kernel
    /// fills the entire struct in one shot.
    pub struct ProcessRusageCounters {
        pub wakeups: u64,
        pub energy_nj: u64,
        pub physical_footprint_bytes: u64,
    }

    #[derive(Clone, Copy)]
    pub struct HostVmCounters {
        pub compressed_memory_bytes: u64,
        pub page_size_bytes: u64,
        pub pageins: u64,
        pub pageouts: u64,
        pub swapins: u64,
        pub swapouts: u64,
        pub compressions: u64,
        pub decompressions: u64,
    }

    /// Read wakeup count and cumulative energy (nanojoules) for a
    /// process in a single `proc_pid_rusage` call.
    ///
    /// `ri_billed_energy` is the XNU scheduler's per-task energy
    /// counter: cumulative nanojoules of CPU + GPU work billed to this
    /// task since process start. It is the same data source Activity
    /// Monitor's "Energy Impact" column draws from.
    pub fn process_counters(pid: u32) -> Option<ProcessRusageCounters> {
        let mut info = RUsageInfoV4::default();
        // SAFETY: This flavor writes one rusage_info_v4 with no size parameter.
        // The complete, aligned C layout is owned exclusively by this call.
        let result = unsafe {
            proc_pid_rusage(
                pid as i32,
                RUSAGE_INFO_V4,
                &mut info as *mut RUsageInfoV4 as *mut c_void,
            )
        };
        (result == 0).then_some(ProcessRusageCounters {
            wakeups: info
                .ri_interrupt_wkups
                .saturating_add(info.ri_pkg_idle_wkups),
            energy_nj: info.ri_billed_energy,
            physical_footprint_bytes: info.ri_phys_footprint,
        })
    }

    /// macOS `proc_taskinfo` (from `<sys/proc_info.h>`). We only read
    /// `pti_threadnum`, but the kernel fills the whole struct, so the layout
    /// must match exactly.
    #[repr(C)]
    #[derive(Default)]
    struct ProcTaskInfo {
        pti_virtual_size: u64,
        pti_resident_size: u64,
        pti_total_user: u64,
        pti_total_system: u64,
        pti_threads_user: u64,
        pti_threads_system: u64,
        pti_policy: i32,
        pti_faults: i32,
        pti_pageins: i32,
        pti_cow_faults: i32,
        pti_messages_sent: i32,
        pti_messages_received: i32,
        pti_syscalls_mach: i32,
        pti_syscalls_unix: i32,
        pti_csw: i32,
        pti_threadnum: i32,
        pti_numrunning: i32,
        pti_priority: i32,
    }

    const PROC_PIDTASKINFO: i32 = 4;

    /// Live thread count via `proc_pidinfo(PROC_PIDTASKINFO)`. `None` when the
    /// process is gone or not inspectable.
    pub fn process_thread_count(pid: u32) -> Option<u32> {
        // SAFETY: The task-info flavor gets an exclusive proc_taskinfo of
        // exactly the supplied byte size. Reject partial replies before use.
        unsafe {
            let mut info = ProcTaskInfo::default();
            let size = mem::size_of::<ProcTaskInfo>() as i32;
            let result = proc_pidinfo(
                pid as i32,
                PROC_PIDTASKINFO,
                0,
                &mut info as *mut _ as *mut c_void,
                size,
            );
            if result != size || info.pti_threadnum < 0 {
                return None;
            }
            Some(info.pti_threadnum as u32)
        }
    }

    const PROC_PIDVNODEPATHINFO: i32 = 9;
    const MAXPATHLEN: usize = 1024;

    #[repr(C, align(8))]
    struct VnodeInfoPath {
        _vip_vi: [u8; 152],
        vip_path: [u8; MAXPATHLEN],
    }

    #[repr(C)]
    struct ProcVnodePathInfo {
        pvi_cdir: VnodeInfoPath,
        _pvi_rdir: VnodeInfoPath,
    }

    pub fn process_cwd(pid: u32) -> Option<String> {
        // SAFETY: Both vnode_info_path records contain only byte arrays,
        // so zero is valid. proc_pidinfo gets their full aligned allocation
        // and byte count. We read only the bounded current-directory field.
        unsafe {
            let mut info: ProcVnodePathInfo = mem::zeroed();
            let size = mem::size_of::<ProcVnodePathInfo>() as i32;
            let result = proc_pidinfo(
                pid as i32,
                PROC_PIDVNODEPATHINFO,
                0,
                &mut info as *mut _ as *mut c_void,
                size,
            );
            if result != size {
                return None;
            }
            let cstr = CStr::from_bytes_until_nul(&info.pvi_cdir.vip_path).ok()?;
            let path = cstr.to_str().ok()?.to_owned();
            if path.is_empty() { None } else { Some(path) }
        }
    }

    /// Each mach_host_self call gives the caller one send right.
    struct HostPort(MachPort);

    impl HostPort {
        fn acquire() -> Option<Self> {
            // SAFETY: mach_host_self takes no arguments. A nonzero returned
            // send right is transferred directly to this non-Clone guard.
            match unsafe { mach_host_self() } {
                0 => None,
                port => Some(Self(port)),
            }
        }
    }

    impl Drop for HostPort {
        fn drop(&mut self) {
            // SAFETY: Release the one host send right acquired in this task.
            // The task port is borrowed from libSystem and remains live.
            unsafe {
                mach_port_deallocate(mach_task_self_, self.0);
            }
        }
    }

    /// Read one coherent VM counter sample. Keeping the cumulative counters
    /// from the same `host_statistics64` call avoids mixing slightly different
    /// instants when deriving traffic rates in the collector.
    pub fn memory_counters() -> Option<HostVmCounters> {
        let host = HostPort::acquire()?;
        // SAFETY: The guard keeps the host right live. Darwin's vm_size_t is
        // pointer-sized. HOST_VM_INFO64 takes the aligned statistics buffer's
        // capacity in integer_t words, not bytes. Both outputs are exclusive.
        unsafe {
            let mut page_size = 0usize;
            if host_page_size(host.0, &mut page_size) != KERN_SUCCESS {
                return None;
            }

            let mut stats = VmStatistics64::default();
            let mut count = (mem::size_of::<VmStatistics64>() / mem::size_of::<i32>()) as u32;
            let result = host_statistics64(
                host.0,
                HOST_VM_INFO64,
                &mut stats as *mut VmStatistics64 as *mut i32,
                &mut count as *mut u32,
            );
            (result == KERN_SUCCESS).then_some(HostVmCounters {
                compressed_memory_bytes: (stats.compressor_page_count as u64)
                    .saturating_mul(page_size as u64),
                page_size_bytes: page_size as u64,
                pageins: stats.pageins,
                pageouts: stats.pageouts,
                swapins: stats.swapins,
                swapouts: stats.swapouts,
                compressions: stats.compressions,
                decompressions: stats.decompressions,
            })
        }
    }

    const HOST_VM_INFO64: i32 = 4;
    const KERN_SUCCESS: i32 = 0;
    const RUSAGE_INFO_V4: i32 = 4;
    const PROCESSOR_CPU_LOAD_INFO: i32 = 2;
    const CPU_STATE_MAX: usize = 4;
    const CPU_STATE_USER: usize = 0;
    const CPU_STATE_SYSTEM: usize = 1;
    const CPU_STATE_IDLE: usize = 2;
    const CPU_STATE_NICE: usize = 3;

    /// Cumulative per-core CPU tick counters from `host_processor_info`.
    #[derive(Clone, Copy)]
    pub struct CoreTicks {
        user: u64,
        system: u64,
        idle: u64,
        nice: u64,
    }

    impl CoreTicks {
        /// Busy percentage (0–100) over the interval since `previous`.
        pub fn busy_percent_since(&self, previous: &CoreTicks) -> f32 {
            let busy = self.user.saturating_sub(previous.user)
                + self.system.saturating_sub(previous.system)
                + self.nice.saturating_sub(previous.nice);
            let idle = self.idle.saturating_sub(previous.idle);
            let total = busy + idle;
            if total == 0 {
                0.0
            } else {
                (busy as f32 / total as f32) * 100.0
            }
        }
    }

    struct ProcessorInfo {
        data: *mut i32,
        count: usize,
    }

    impl Drop for ProcessorInfo {
        fn drop(&mut self) {
            // SAFETY: host_processor_info transfers a single VM region to
            // this task. Its u32 count is in i32 words and fits usize on macOS.
            unsafe {
                vm_deallocate(
                    mach_task_self_,
                    self.data as usize,
                    self.count * mem::size_of::<i32>(),
                );
            }
        }
    }

    /// Read cumulative per-logical-core CPU ticks. Empty on failure.
    pub fn per_core_ticks() -> Vec<CoreTicks> {
        let Some(host) = HostPort::acquire() else {
            return Vec::new();
        };
        let mut core_count: u32 = 0;
        let mut info: *mut i32 = ptr::null_mut();
        let mut info_count: u32 = 0;
        // SAFETY: The host guard outlives the synchronous call. The three
        // disjoint out-pointers receive the core count, region and word count.
        let result = unsafe {
            host_processor_info(
                host.0,
                PROCESSOR_CPU_LOAD_INFO,
                &mut core_count,
                &mut info,
                &mut info_count,
            )
        };
        if result != KERN_SUCCESS || info.is_null() {
            return Vec::new();
        }
        let info = ProcessorInfo {
            data: info,
            count: info_count as usize,
        };
        // SAFETY: A successful Mach call returns an aligned, initialized
        // array of info_count integer_t words. Its byte size fits isize on
        // 64-bit macOS and the guard owns it until the copied ticks are built.
        let values = unsafe { std::slice::from_raw_parts(info.data, info.count) };
        values
            .chunks_exact(CPU_STATE_MAX)
            .take(core_count as usize)
            .map(|core| CoreTicks {
                user: core[CPU_STATE_USER] as u32 as u64,
                system: core[CPU_STATE_SYSTEM] as u32 as u64,
                idle: core[CPU_STATE_IDLE] as u32 as u64,
                nice: core[CPU_STATE_NICE] as u32 as u64,
            })
            .collect()
    }

    /// `(performance, efficiency)` logical-core counts via sysctl. `(0, 0)` on
    /// Intel or when unavailable.
    pub fn core_perflevel_counts() -> (usize, usize) {
        (
            sysctl_u32("hw.perflevel0.logicalcpu").unwrap_or(0) as usize,
            sysctl_u32("hw.perflevel1.logicalcpu").unwrap_or(0) as usize,
        )
    }

    fn sysctl_u32(name: &str) -> Option<u32> {
        let cname = std::ffi::CString::new(name).ok()?;
        let mut value: u32 = 0;
        let mut size = mem::size_of::<u32>();
        // SAFETY: The name is NUL-terminated and the read-only request gives
        // the kernel exclusive access to one u32 and its exact byte capacity.
        let result = unsafe {
            sysctlbyname(
                cname.as_ptr(),
                &mut value as *mut u32 as *mut c_void,
                &mut size,
                ptr::null_mut(),
                0,
            )
        };
        (result == 0 && size == mem::size_of::<u32>()).then_some(value)
    }

    /// macOS `rusage_info_v4` — a strict superset of v2 that adds QoS
    /// time buckets, instruction/cycle counters, and (critically for us)
    /// `ri_billed_energy` / `ri_serviced_energy`. The field layout
    /// matches `/usr/include/sys/resource.h` on macOS 12+.
    ///
    /// We upgrade from v2 → v4 so we can read the energy counter in the
    /// same syscall that already fetches wakeup counts. The kernel fills
    /// the entire struct in one shot regardless of which fields the caller
    /// actually inspects, so the marginal cost of reading 37 fields
    /// instead of 19 is the buffer allocation (still stack, still tiny).
    #[repr(C)]
    #[derive(Default)]
    struct RUsageInfoV4 {
        // ── v0 fields ──
        ri_uuid: [u8; 16],
        ri_user_time: u64,
        ri_system_time: u64,
        ri_pkg_idle_wkups: u64,
        ri_interrupt_wkups: u64,
        ri_pageins: u64,
        ri_wired_size: u64,
        ri_resident_size: u64,
        ri_phys_footprint: u64,
        ri_proc_start_abstime: u64,
        ri_proc_exit_abstime: u64,
        // ── v1 fields (child counters) ──
        ri_child_user_time: u64,
        ri_child_system_time: u64,
        ri_child_pkg_idle_wkups: u64,
        ri_child_interrupt_wkups: u64,
        ri_child_pageins: u64,
        ri_child_elapsed_abstime: u64,
        // ── v2 fields (disk I/O) ──
        ri_diskio_bytesread: u64,
        ri_diskio_byteswritten: u64,
        // ── v3 fields (QoS time buckets) ──
        ri_cpu_time_qos_default: u64,
        ri_cpu_time_qos_maintenance: u64,
        ri_cpu_time_qos_background: u64,
        ri_cpu_time_qos_utility: u64,
        ri_cpu_time_qos_legacy: u64,
        ri_cpu_time_qos_user_initiated: u64,
        ri_cpu_time_qos_user_interactive: u64,
        ri_billed_system_time: u64,
        ri_serviced_system_time: u64,
        // ── v4 fields (counters + energy) ──
        ri_logical_writes: u64,
        ri_lifetime_max_phys_footprint: u64,
        ri_instructions: u64,
        ri_cycles: u64,
        /// Cumulative nanojoules of CPU+GPU energy billed to this task.
        ri_billed_energy: u64,
        ri_serviced_energy: u64,
        ri_interval_max_phys_footprint: u64,
        ri_runnable_time: u64,
    }

    // proc_pid_rusage has no caller-supplied length: guard this ABI at build time.
    const _: () = assert!(mem::size_of::<RUsageInfoV4>() == 296);

    #[repr(C)]
    #[derive(Default)]
    struct VmStatistics64 {
        free_count: u32,
        active_count: u32,
        inactive_count: u32,
        wire_count: u32,
        zero_fill_count: u64,
        reactivations: u64,
        pageins: u64,
        pageouts: u64,
        faults: u64,
        cow_faults: u64,
        lookups: u64,
        hits: u64,
        purges: u64,
        purgeable_count: u32,
        speculative_count: u32,
        decompressions: u64,
        compressions: u64,
        swapins: u64,
        swapouts: u64,
        compressor_page_count: u32,
        throttled_count: u32,
        external_page_count: u32,
        internal_page_count: u32,
        total_uncompressed_pages_in_compressor: u64,
    }

    fn thermal_state() -> ThermalState {
        match ns_process_info_thermal_state() {
            1 => ThermalState::Fair,
            2 => ThermalState::Serious,
            3 => ThermalState::Critical,
            _ => ThermalState::Nominal,
        }
    }

    fn low_power_mode_enabled() -> bool {
        ns_process_info_low_power_mode_enabled()
    }

    /// One non-null reference returned under Core Foundation's Create/Copy rule.
    struct OwnedCf<T>(*const T);

    impl<T> Drop for OwnedCf<T> {
        fn drop(&mut self) {
            // SAFETY: Each owner wraps one retained Create/Copy result. Get
            // results are borrowed separately and never passed to this guard.
            unsafe { CFRelease(self.0.cast()) };
        }
    }

    /// Read one pass of power-source info from IOKit.
    ///
    /// `IOPSCopyPowerSourcesInfo` / `IOPSGetPowerSourceDescription` return one
    /// CF dictionary per attached source. On laptops the internal battery is
    /// always the first source; on iMacs/Mac minis there is no source at all
    /// (`on_battery=false`, all optional fields `None`).
    ///
    /// This function reads the extended health keys Apple documents for the
    /// same dictionary: `Cycle Count`, `DesignCapacity`, `BatteryHealth`, and
    /// `Temperature`. `Max Capacity` is treated as the current full-charge
    /// value for computing a health ratio against `DesignCapacity`.
    ///
    /// `Temperature` is reported in centi-degrees Kelvin (e.g. `3013` = 28.15°C);
    /// values outside `-40..=100°C` are dropped as obvious garbage.
    #[allow(clippy::collapsible_if)]
    fn power_state() -> PowerState {
        // SAFETY: The snapshot and list own the Copy results until all
        // borrowed power-source descriptions have been read. Only pass
        // in-bounds members of this snapshot's list to its description API.
        unsafe {
            let snapshot = IOPSCopyPowerSourcesInfo();
            if snapshot.is_null() {
                return PowerState {
                    on_battery: false,
                    charge_percent: None,
                    health: None,
                };
            }

            let snapshot = OwnedCf(snapshot);
            let providing_type =
                cfstring_to_rust_string(IOPSGetProvidingPowerSourceType(snapshot.0));
            let on_battery = providing_type.as_deref() != Some(K_IO_PM_AC_POWER_KEY);
            let mut charge_percent = None;
            let mut health: Option<BatteryHealthSnapshot> = None;

            let list = IOPSCopyPowerSourcesList(snapshot.0);
            if !list.is_null() {
                let list = OwnedCf(list);
                let count = CFArrayGetCount(list.0);
                for index in 0..count {
                    let source = CFArrayGetValueAtIndex(list.0, index);
                    if source.is_null() {
                        continue;
                    }
                    let description = IOPSGetPowerSourceDescription(snapshot.0, source);
                    if description.is_null()
                        || !cf_dictionary_bool(description, K_IOPS_IS_PRESENT_KEY)
                    {
                        continue;
                    }

                    let current_capacity =
                        cf_dictionary_i32(description, K_IOPS_CURRENT_CAPACITY_KEY);
                    let max_capacity = cf_dictionary_i32(description, K_IOPS_MAX_CAPACITY_KEY);
                    if let (Some(current_capacity), Some(max_capacity)) =
                        (current_capacity, max_capacity)
                        && max_capacity > 0
                    {
                        let percent = ((current_capacity as f32 / max_capacity as f32) * 100.0)
                            .round()
                            .clamp(0.0, 100.0) as u8;
                        charge_percent = Some(percent);
                    }

                    // Extended health fields — each is optional because older
                    // Macs or non-Apple batteries may not expose them all.
                    //
                    // `None` and `Some(0)` are deliberately distinct here.
                    // `None` means the IOPS dictionary did not provide the
                    // key on this tick (could be a Mac mini, an older
                    // macOS, a third-party USB-C battery, etc.). `Some(0)`
                    // would only arise from a genuinely-zero reading and
                    // we do not currently have a code path that produces
                    // one — but the type distinction prevents downstream
                    // code from confusing "brand-new battery" with
                    // "sensor not reporting".
                    let cycle_count = cf_dictionary_i32(description, K_IOPS_CYCLE_COUNT_KEY)
                        .and_then(|value| u32::try_from(value).ok());
                    let design_capacity =
                        cf_dictionary_i32(description, K_IOPS_DESIGN_CAPACITY_KEY)
                            .and_then(|value| u32::try_from(value).ok())
                            .filter(|value| *value > 0);
                    let max_capacity_mah = max_capacity
                        .and_then(|value| u32::try_from(value).ok())
                        .filter(|value| *value > 0);
                    let health_percent = match (design_capacity, max_capacity_mah) {
                        (Some(design), Some(current)) if design > 0 => {
                            Some((current as f32 / design as f32 * 100.0).clamp(0.0, 100.0))
                        }
                        _ => None,
                    };
                    let condition = cf_dictionary_string(description, K_IOPS_BATTERY_HEALTH_KEY)
                        .map(|value| match value.as_str() {
                            "Good" => BatteryCondition::Good,
                            "Fair" => BatteryCondition::Fair,
                            "Poor" => BatteryCondition::Poor,
                            "Check Battery" | "Service Battery" | "Replace Soon"
                            | "Replace Now" => BatteryCondition::ServiceBattery,
                            _ => BatteryCondition::Unknown,
                        })
                        .unwrap_or(BatteryCondition::Unknown);
                    let temperature_celsius =
                        cf_dictionary_i32(description, K_IOPS_TEMPERATURE_KEY).and_then(
                            |centi_kelvin| {
                                let celsius = (centi_kelvin as f32 / 100.0) - 273.15;
                                (-40.0..=100.0).contains(&celsius).then_some(celsius)
                            },
                        );

                    // Only emit a BatteryHealthSnapshot when we actually
                    // have at least one meaningful field — otherwise a
                    // desktop Mac with no battery would still surface an
                    // empty health record instead of `None`.
                    if design_capacity.is_some()
                        || cycle_count.is_some()
                        || condition != BatteryCondition::Unknown
                    {
                        health = Some(BatteryHealthSnapshot {
                            cycle_count,
                            design_capacity_mah: design_capacity,
                            max_capacity_mah,
                            health_percent,
                            condition,
                            temperature_celsius,
                        });
                    }
                    break;
                }
            }

            PowerState {
                on_battery,
                charge_percent,
                health,
            }
        }
    }

    fn ns_process_info_thermal_state() -> isize {
        // SAFETY: -[NSProcessInfo thermalState] takes only self and the
        // registered selector and returns an NSInteger on supported macOS.
        unsafe {
            let process_info = ns_process_info();
            let selector = sel_registerName(c"thermalState".as_ptr().cast());
            let send: unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize =
                mem::transmute(objc_msgSend as *const ());
            send(process_info, selector)
        }
    }

    fn ns_process_info_low_power_mode_enabled() -> bool {
        #[cfg(target_arch = "aarch64")]
        type ObjcBool = bool;
        #[cfg(not(target_arch = "aarch64"))]
        type ObjcBool = i8;
        // SAFETY: -[NSProcessInfo isLowPowerModeEnabled] takes no explicit
        // arguments. Its BOOL return uses C bool on arm64 and signed char on Intel.
        unsafe {
            let process_info = ns_process_info();
            let selector = sel_registerName(c"isLowPowerModeEnabled".as_ptr().cast());
            let send: unsafe extern "C" fn(*mut c_void, *mut c_void) -> ObjcBool =
                mem::transmute(objc_msgSend as *const ());
            send(process_info, selector) != ObjcBool::default()
        }
    }

    fn ns_process_info() -> *mut c_void {
        // SAFETY: Foundation provides the named class. +processInfo takes
        // only Class and SEL and returns its borrowed, process-wide singleton.
        // Both lookup names are static NUL-terminated strings.
        unsafe {
            let cls = objc_getClass(c"NSProcessInfo".as_ptr().cast());
            let selector = sel_registerName(c"processInfo".as_ptr().cast());
            let send: unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
                mem::transmute(objc_msgSend as *const ());
            send(cls, selector)
        }
    }

    fn cf_dictionary_value(dictionary: CFDictionaryRef, key: &str) -> Option<CFTypeRef> {
        let key = std::ffi::CString::new(key).ok()?;
        // SAFETY: The UTF-8 bytes stay NUL-terminated through Create, which
        // copies them. The caller holds the IOPS or registry dictionary live
        // while reading the borrowed value. Only the created key is ours.
        unsafe {
            let key =
                CFStringCreateWithCString(kCFAllocatorDefault, key.as_ptr(), kCFStringEncodingUTF8);
            if key.is_null() {
                return None;
            }
            let key = OwnedCf(key);
            let mut value = ptr::null();
            let found = CFDictionaryGetValueIfPresent(dictionary, key.0.cast(), &mut value);
            (found != 0 && !value.is_null()).then_some(value)
        }
    }

    fn cf_dictionary_bool(dictionary: CFDictionaryRef, key: &str) -> bool {
        let Some(value) = cf_dictionary_value(dictionary, key) else {
            return false;
        };
        // SAFETY: The dictionary retains this non-null CF object. Only
        // actual CFBoolean instances can reach the Boolean accessor.
        unsafe { CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value.cast()) }
    }

    fn cf_dictionary_i32(dictionary: CFDictionaryRef, key: &str) -> Option<i32> {
        let value = cf_dictionary_value(dictionary, key)?;
        // SAFETY: This dictionary-owned object must be a CFNumber before
        // conversion. The output's type and size match kCFNumberSInt32Type.
        unsafe {
            if CFGetTypeID(value) != CFNumberGetTypeID() {
                return None;
            }

            let mut number = 0i32;
            let success = CFNumberGetValue(
                value.cast(),
                kCFNumberSInt32Type,
                &mut number as *mut i32 as *mut c_void,
            );
            success.then_some(number)
        }
    }

    /// Read a string-valued entry from a CF dictionary.
    ///
    /// Used for `BatteryHealth` which returns human-readable condition
    /// strings ("Good", "Fair", "Poor", "Service Battery"). The caller maps
    /// those strings to our typed `BatteryCondition` enum.
    fn cf_dictionary_string(dictionary: CFDictionaryRef, key: &str) -> Option<String> {
        cfstring_to_rust_string(cf_dictionary_value(dictionary, key)?.cast())
    }

    fn cfstring_to_rust_string(value: CFStringRef) -> Option<String> {
        // SAFETY: The IOPS snapshot or dictionary owns this borrowed CF
        // object. Check its runtime type before copying at most buffer.len()
        // bytes and require a terminator within that allocation.
        unsafe {
            if value.is_null() || CFGetTypeID(value.cast()) != CFStringGetTypeID() {
                return None;
            }

            let mut buffer = [0u8; 256];
            let success = CFStringGetCString(
                value,
                buffer.as_mut_ptr().cast(),
                buffer.len() as isize,
                kCFStringEncodingUTF8,
            );
            if success == 0 {
                return None;
            }
            Some(
                CStr::from_bytes_until_nul(&buffer)
                    .ok()?
                    .to_string_lossy()
                    .into_owned(),
            )
        }
    }

    /// Sample SMART data for every physical disk.
    ///
    /// macOS does not publish NVMe SMART data through a public Rust-friendly
    /// API — `IONVMeSMARTUserClient` requires opening an IOUserClient with
    /// privileges that the sandboxed app does not hold. The pragmatic path is
    /// to read whole-disk identifiers directly from IORegistry, then shell out
    /// to `diskutil info -plist <id>` for Apple's supported SMART summary.
    /// That avoids a periodic `diskutil list` subprocess and still preserves
    /// wear, spare, temperature, and SMART status fidelity.
    ///
    /// If IORegistry enumeration fails, we fall back to `diskutil list -plist
    /// physical` for compatibility. `diskutil info -plist <id>` returns the
    /// SMART status and a nested
    ///   `SMARTDeviceSpecificKeysMayVaryNotGuaranteed` dictionary with the
    ///   actual counters (percentage used, spare, temperature, hours).
    ///
    /// Each call that fails (no such device, unsupported drive) is skipped
    /// silently rather than aborting the whole sample — a single flaky
    /// external enclosure shouldn't black out the disk panel.
    pub fn sample_disks() -> Vec<DiskHealthSnapshot> {
        let device_ids = native_whole_disk_identifiers()
            .filter(|device_ids| !device_ids.is_empty())
            .or_else(|| {
                run_diskutil(&["list", "-plist", "physical"])
                    .map(|list_plist| parse_whole_disk_identifiers(&list_plist))
            })
            .unwrap_or_default();
        let mut disks = Vec::with_capacity(device_ids.len());
        for device_id in device_ids {
            let Some(info_plist) = run_diskutil(&["info", "-plist", &device_id]) else {
                continue;
            };
            if let Some(snapshot) = parse_disk_info(&device_id, &info_plist) {
                disks.push(snapshot);
            }
        }
        disks
    }

    struct OwnedIoObject(IoObject);

    impl Drop for OwnedIoObject {
        fn drop(&mut self) {
            // SAFETY: Each successful match iterator and each nonzero Next
            // result transfers one IOKit reference to a separate guard.
            unsafe { IOObjectRelease(self.0) };
        }
    }

    fn registry_samples<T>(
        class_name: &CStr,
        read: impl Fn(&OwnedIoObject, CFDictionaryRef) -> Option<T>,
    ) -> Option<Vec<T>> {
        // SAFETY: The class name is NUL-terminated for the synchronous lookup.
        let matching = unsafe { IOServiceMatching(class_name.as_ptr()) };
        if matching.is_null() {
            return None;
        }

        let mut iterator: IoIterator = 0;
        // SAFETY: IOKit consumes the matching dictionary even on error.
        // Port zero requests the default master port. The iterator out-slot
        // is unique and read only when the call succeeds.
        let result = unsafe { IOServiceGetMatchingServices(0, matching, &mut iterator) };
        if result != KERN_SUCCESS || iterator == 0 {
            return None;
        }

        let iterator = OwnedIoObject(iterator);
        let mut samples = Vec::new();
        loop {
            // SAFETY: The guard owns this nonzero iterator through traversal.
            let entry = unsafe { IOIteratorNext(iterator.0) };
            if entry == 0 {
                break;
            }
            let entry = OwnedIoObject(entry);
            let mut properties: CFMutableDictionaryRef = ptr::null_mut();
            // SAFETY: The entry remains owned during the call. A successful
            // call writes a retained dictionary to our exclusive out-pointer.
            let result = unsafe {
                IORegistryEntryCreateCFProperties(entry.0, &mut properties, kCFAllocatorDefault, 0)
            };
            if result != KERN_SUCCESS || properties.is_null() {
                continue;
            }
            let properties = OwnedCf(properties.cast_const());
            if let Some(sample) = read(&entry, properties.0) {
                samples.push(sample);
            }
        }
        Some(samples)
    }

    fn native_whole_disk_identifiers() -> Option<Vec<String>> {
        let mut identifiers = registry_samples(c"IOMedia", native_whole_disk_identifier)?;
        identifiers.sort();
        identifiers.dedup();
        Some(identifiers)
    }

    fn native_whole_disk_identifier(
        entry: &OwnedIoObject,
        properties: CFDictionaryRef,
    ) -> Option<String> {
        let entry_name = io_registry_entry_name(entry).unwrap_or_default();
        let whole = cf_dictionary_bool(properties, "Whole");
        let bsd_name = cf_dictionary_string(properties, "BSD Name");
        let content = cf_dictionary_string(properties, "Content");
        accept_iomedia_disk_identifier(&entry_name, bsd_name.as_deref(), content.as_deref(), whole)
    }

    fn io_registry_entry_name(entry: &OwnedIoObject) -> Option<String> {
        let mut buffer = [0u8; 256];
        // SAFETY: The entry remains retained and the writable buffer covers
        // the complete io_name_t. Decode only within that buffer on success.
        let result = unsafe { IORegistryEntryGetName(entry.0, buffer.as_mut_ptr().cast()) };
        if result != KERN_SUCCESS {
            return None;
        }
        CStr::from_bytes_until_nul(&buffer)
            .ok()
            .map(|name| name.to_string_lossy().trim().to_owned())
            .filter(|name| !name.is_empty())
    }

    fn accept_iomedia_disk_identifier(
        entry_name: &str,
        bsd_name: Option<&str>,
        content: Option<&str>,
        whole: bool,
    ) -> Option<String> {
        if !whole {
            return None;
        }
        let bsd_name = bsd_name?;
        if !is_whole_disk_bsd_name(bsd_name) {
            return None;
        }
        let content = content.unwrap_or_default();
        if !(content.is_empty()
            || content.ends_with("_partition_scheme")
            || content == "Apple_partition_scheme")
        {
            return None;
        }
        if entry_name.to_ascii_lowercase().contains("disk image") {
            return None;
        }
        Some(bsd_name.to_owned())
    }

    fn is_whole_disk_bsd_name(value: &str) -> bool {
        value.strip_prefix("disk").is_some_and(|suffix| {
            !suffix.is_empty() && suffix.chars().all(|ch| ch.is_ascii_digit())
        })
    }

    fn run_diskutil(args: &[&str]) -> Option<String> {
        let output = std::process::Command::new("/usr/sbin/diskutil")
            .args(args)
            .output()
            .ok()?;
        if !output.status.success() {
            return None;
        }
        String::from_utf8(output.stdout).ok()
    }

    /// Extract the whole-disk identifiers (`disk0`, `disk1`, ...) from
    /// `diskutil list -plist physical` output.
    ///
    /// The plist holds a top-level array `WholeDisks` whose entries are the
    /// identifiers we need. We avoid pulling in a plist parser crate and
    /// instead walk the XML line-by-line — the format is dead-simple and
    /// stable:
    ///
    /// ```xml
    /// <key>WholeDisks</key>
    /// <array>
    ///     <string>disk0</string>
    ///     <string>disk1</string>
    /// </array>
    /// ```
    fn parse_whole_disk_identifiers(plist: &str) -> Vec<String> {
        let mut identifiers = Vec::new();
        let mut inside_whole_disks = false;
        for line in plist.lines().map(str::trim) {
            if line == "<key>WholeDisks</key>" {
                // The matching <array> opens on the next line.
                inside_whole_disks = true;
                continue;
            }
            if inside_whole_disks {
                if line.starts_with("</array>") {
                    break;
                }
                if let Some(id) = line
                    .strip_prefix("<string>")
                    .and_then(|rest| rest.strip_suffix("</string>"))
                {
                    identifiers.push(id.to_owned());
                }
            }
        }
        identifiers
    }

    /// Parse the interesting fields out of `diskutil info -plist <id>` output.
    ///
    /// Two tiers of keys:
    /// - Top-level scalars (`IORegistryEntryName`, `TotalSize`, `SMARTStatus`)
    ///   map to model fields directly. These are read **at depth 1** — the
    ///   immediate children of the root `<dict>`. `diskutil` sometimes nests
    ///   duplicate keys inside sub-dicts like `ParentWholeDisk`, so a naive
    ///   first-match lexical scan can silently return the wrong value.
    /// - The nested `SMARTDeviceSpecificKeysMayVaryNotGuaranteed` dict holds
    ///   NVMe-specific counters (`PERCENTAGE_USED`, `TEMPERATURE`, etc.).
    ///   Missing keys are `None` so the UI can render "—" instead of
    ///   inventing a zero.
    ///
    /// Returns `None` when the disk has no identifying fields at all — a
    /// plist with blank model, zero total size, and no SMART status is
    /// almost certainly garbage or a format change in `diskutil` and we
    /// would rather skip the drive than render a mystery row.
    ///
    /// `TEMPERATURE` is reported in tenths of a Kelvin, matching the NVMe
    /// spec. The conversion to Celsius is `(value / 10) - 273.15`. The
    /// accepted range is `-40..=120°C` — distressed NVMe drives under
    /// sustained load can legitimately hit 100-110°C, so clipping at 100°C
    /// would silently drop the exact readings we most want to surface.
    fn parse_disk_info(device_id: &str, plist: &str) -> Option<DiskHealthSnapshot> {
        let top_level = extract_dict_body(plist, 1)?;
        let model = find_string_in_body(&top_level, "IORegistryEntryName").unwrap_or_default();
        let total_size_bytes = find_integer_in_body(&top_level, "TotalSize")
            .and_then(|value| u64::try_from(value).ok())
            .unwrap_or(0);
        let smart_status = find_string_in_body(&top_level, "SMARTStatus").unwrap_or_default();

        // Garbage-in guard: if we got zero identifying information, there is
        // nothing useful to report. Reporting a phantom drive would be worse
        // than skipping one.
        if model.is_empty() && total_size_bytes == 0 && smart_status.is_empty() {
            return None;
        }

        let status = match smart_status.as_str() {
            "Verified" => DiskHealthStatus::Healthy,
            "Failing" => DiskHealthStatus::Failing,
            "Not Supported" | "" => DiskHealthStatus::NotSupported,
            _ => DiskHealthStatus::Unknown,
        };

        // SMART counters live inside the nested dict. Scoped extraction
        // means every key lookup is unambiguous — no accidental collisions
        // with top-level or other sub-dict entries.
        let smart_body =
            extract_named_section_body(plist, "SMARTDeviceSpecificKeysMayVaryNotGuaranteed")
                .unwrap_or_default();
        let percentage_used = find_integer_in_body(&smart_body, "PERCENTAGE_USED")
            .and_then(|value| u8::try_from(value).ok());
        let available_spare = find_integer_in_body(&smart_body, "AVAILABLE_SPARE")
            .and_then(|value| u8::try_from(value).ok());
        let power_on_hours = find_integer_in_body(&smart_body, "POWER_ON_HOURS_0")
            .and_then(|value| u64::try_from(value).ok());
        let power_cycles = find_integer_in_body(&smart_body, "POWER_CYCLES_0")
            .and_then(|value| u64::try_from(value).ok());
        let media_errors = find_integer_in_body(&smart_body, "MEDIA_ERRORS_0")
            .and_then(|value| u64::try_from(value).ok());
        let temperature_celsius =
            find_integer_in_body(&smart_body, "TEMPERATURE").and_then(|value| {
                // NVMe TEMPERATURE is 1/10 Kelvin.
                let celsius = (value as f32 / 10.0) - 273.15;
                (-40.0..=120.0).contains(&celsius).then_some(celsius)
            });

        // Elevate "healthy but nearing wear-out" to Warning so the UI can
        // distinguish "all good" from "back up your data soon" even while
        // macOS still considers the drive Verified.
        let status = if matches!(status, DiskHealthStatus::Healthy)
            && percentage_used.map(|value| value >= 80).unwrap_or(false)
        {
            DiskHealthStatus::Warning
        } else {
            status
        };

        Some(DiskHealthSnapshot {
            device_identifier: device_id.to_owned(),
            model,
            total_size_bytes,
            status,
            temperature_celsius,
            percentage_used,
            available_spare_percent: available_spare,
            power_on_hours,
            power_cycles,
            media_errors,
        })
    }

    /// Return the body of a `<dict>` opened at a specific nesting depth.
    ///
    /// Depth 1 is the first `<dict>` encountered — the root dict in a
    /// standard plist. Depth 2 would be a `<dict>` nested inside the root.
    /// We track nesting with a stack of open/close counters so the returned
    /// slice contains only the content at `target_depth`, with all nested
    /// dicts **removed entirely** rather than flattened. That makes
    /// `find_string_in_body` / `find_integer_in_body` unable to cross a
    /// nested boundary by accident.
    fn extract_dict_body(plist: &str, target_depth: usize) -> Option<String> {
        let mut depth = 0usize;
        let mut collecting_depth: Option<usize> = None;
        let mut skip_nested_depth: Option<usize> = None;
        let mut collected = String::new();
        for raw in plist.lines() {
            let line = raw.trim();
            let is_dict_open = line == "<dict>" || line.ends_with("<dict>");
            let is_dict_close = line == "</dict>";

            // Entering a new dict: increment depth, decide what to do with
            // the new level.
            if is_dict_open {
                depth += 1;
                if depth == target_depth && collecting_depth.is_none() {
                    collecting_depth = Some(target_depth);
                    continue;
                }
                // If we're already collecting and this is a nested dict,
                // record it as a skip region so its keys don't leak in.
                if collecting_depth.is_some() && skip_nested_depth.is_none() {
                    skip_nested_depth = Some(depth);
                }
                continue;
            }

            if is_dict_close {
                if let Some(skip_at) = skip_nested_depth
                    && depth == skip_at
                {
                    skip_nested_depth = None;
                }
                if let Some(collecting_at) = collecting_depth
                    && depth == collecting_at
                {
                    // Closing the dict we were collecting — we're done.
                    return Some(collected);
                }
                depth = depth.saturating_sub(1);
                continue;
            }

            if collecting_depth.is_some() && skip_nested_depth.is_none() {
                collected.push_str(line);
                collected.push('\n');
            }
        }
        // Reached EOF without a matching close — return what we have so a
        // malformed-but-mostly-complete plist still yields data.
        (!collected.is_empty()).then_some(collected)
    }

    /// Walk the original plist text and return the body of the `<dict>`
    /// that immediately follows `<key>SECTION</key>`.
    ///
    /// This is distinct from `extract_dict_body` which operates on an
    /// already-scoped body. `extract_named_section_body` is used for the
    /// one nested section we actually care about (the NVMe SMART counters),
    /// and avoids the ambiguity of a general "find any key" scan by
    /// anchoring on the key's exact name before consuming the matching
    /// dict body.
    ///
    /// The returned body has further-nested dicts removed the same way
    /// `extract_dict_body` handles them, so `find_integer_in_body` on the
    /// result is unambiguous.
    fn extract_named_section_body(plist: &str, section_key: &str) -> Option<String> {
        let key_line = format!("<key>{section_key}</key>");
        let mut found_key = false;
        let mut depth = 0usize;
        let mut collecting_at: Option<usize> = None;
        let mut skip_nested_depth: Option<usize> = None;
        let mut collected = String::new();
        for raw in plist.lines() {
            let line = raw.trim();
            if !found_key {
                if line == key_line {
                    found_key = true;
                }
                continue;
            }

            let is_dict_open = line == "<dict>" || line.ends_with("<dict>");
            let is_dict_close = line == "</dict>";

            if is_dict_open {
                depth += 1;
                if collecting_at.is_none() {
                    // The dict that opens right after our target key —
                    // start collecting its body.
                    collecting_at = Some(depth);
                    continue;
                }
                // Nested dict inside our target — skip its contents.
                if skip_nested_depth.is_none() {
                    skip_nested_depth = Some(depth);
                }
                continue;
            }

            if is_dict_close {
                if let Some(skip_at) = skip_nested_depth
                    && depth == skip_at
                {
                    skip_nested_depth = None;
                }
                if let Some(collecting) = collecting_at
                    && depth == collecting
                {
                    return Some(collected);
                }
                depth = depth.saturating_sub(1);
                continue;
            }

            if collecting_at.is_some() && skip_nested_depth.is_none() {
                collected.push_str(line);
                collected.push('\n');
            }
        }
        None
    }

    /// Return the `<string>…</string>` body that follows a given `<key>` in
    /// a flattened (depth-scoped) body string.
    ///
    /// The input is the output of `extract_dict_body`, so nested dicts have
    /// already been removed and every key match is unambiguous within its
    /// scope.
    fn find_string_in_body(body: &str, key: &str) -> Option<String> {
        let key_line = format!("<key>{key}</key>");
        let mut lines = body.lines().map(str::trim);
        while let Some(line) = lines.next() {
            if line == key_line {
                let next = lines.next()?;
                return next
                    .strip_prefix("<string>")
                    .and_then(|rest| rest.strip_suffix("</string>"))
                    .map(|value| value.to_owned());
            }
        }
        None
    }

    /// Return the `<integer>` value that follows a given `<key>` in a
    /// flattened body string.
    fn find_integer_in_body(body: &str, key: &str) -> Option<i64> {
        let key_line = format!("<key>{key}</key>");
        let mut lines = body.lines().map(str::trim);
        while let Some(line) = lines.next() {
            if line == key_line {
                let next = lines.next()?;
                return next
                    .strip_prefix("<integer>")
                    .and_then(|rest| rest.strip_suffix("</integer>"))
                    .and_then(|value| value.parse().ok());
            }
        }
        None
    }

    /// Sample battery levels for wireless input peripherals directly from
    /// IORegistry. This replaces the old `ioreg` subprocess path on the
    /// periodic collector tick while keeping the same source of truth:
    /// `AppleDeviceManagementHIDEventService` entries with `BatteryPercent`,
    /// `Product`, `DeviceAddress`, and `Transport` properties.
    pub fn sample_bluetooth_devices() -> Vec<BluetoothDeviceBattery> {
        registry_samples(c"AppleDeviceManagementHIDEventService", |_, properties| {
            bluetooth_device_from_properties(properties)
        })
        .unwrap_or_default()
    }

    fn bluetooth_device_from_properties(
        properties: CFDictionaryRef,
    ) -> Option<BluetoothDeviceBattery> {
        let transport = cf_dictionary_string(properties, "Transport");
        if matches!(transport.as_deref(), Some("FIFO")) {
            return None;
        }

        let battery_percent = cf_dictionary_i32(properties, "BatteryPercent")
            .and_then(|value| u8::try_from(value).ok());
        battery_percent?;

        let name = cf_dictionary_string(properties, "Product")
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| "Unknown device".to_owned());
        let address = cf_dictionary_string(properties, "DeviceAddress").unwrap_or_default();
        let device_type = classify_bluetooth_device(&name);

        Some(BluetoothDeviceBattery {
            name,
            address,
            battery_percent,
            device_type,
        })
    }

    /// Split ioreg output into per-device blocks and extract the fields we care
    /// about.
    ///
    /// `ioreg -r -l` emits one node per `+-o` marker and prints its
    /// properties inside a `{ … }` block. On Apple Silicon, matching
    /// `AppleDeviceManagementHIDEventService` can return both the
    /// top-level HID parent **and** a nested `IOHIDEventServiceUserClient`
    /// child whose properties live inside a sub-block indented further
    /// right:
    ///
    /// ```text
    /// +-o AppleDeviceManagementHIDEventService ...
    ///   | {
    ///   |   "Product" = "Magic Keyboard"
    ///   |   "BatteryPercent" = 42
    ///   | }
    ///   |
    ///   +-o IOHIDEventServiceUserClient ...
    ///       {
    ///         "IOUserClientCreator" = "pid 386, WindowServer"
    ///       }
    /// ```
    ///
    /// The previous implementation only split on column-zero `+-o` markers,
    /// so the nested child's property block stayed glued onto the parent.
    /// That is a silent-failure waiting to happen: if a future ioreg output
    /// ever puts a conflicting `Product` or `BatteryPercent` inside a child
    /// node, the parent row would silently absorb it.
    ///
    /// The fix is two-fold:
    /// 1. Split device blocks on **any** `+-o` marker regardless of indent.
    /// 2. Inside each block, only collect property lines that lie between
    ///    that block's own `{` and `}` — anything after the closing brace
    ///    belongs to a sibling or child and is discarded by the block
    ///    boundary, even though the parser already isolates it.
    #[cfg(test)]
    fn parse_bluetooth_devices(ioreg_output: &str) -> Vec<BluetoothDeviceBattery> {
        let mut devices = Vec::new();
        let mut current: Option<Vec<&str>> = None;
        for line in ioreg_output.lines() {
            if is_ioreg_node_marker(line) {
                if let Some(block) = current.take()
                    && let Some(device) = parse_bluetooth_block(&block)
                {
                    devices.push(device);
                }
                current = Some(Vec::new());
                continue;
            }
            if let Some(block) = current.as_mut() {
                block.push(line);
            }
        }
        if let Some(block) = current
            && let Some(device) = parse_bluetooth_block(&block)
        {
            devices.push(device);
        }
        devices
    }

    /// Detect a `+-o` node marker at any indent level.
    ///
    /// `ioreg` prefixes nested children with whitespace and optional `|`
    /// continuation bars. A top-level node looks like `+-o Foo`, a first-
    /// level child looks like `  +-o Bar`, and deeper descendants add more
    /// indent. We only care about locating the marker itself, so we trim
    /// leading whitespace and the vertical-bar decoration before checking.
    #[cfg(test)]
    fn is_ioreg_node_marker(line: &str) -> bool {
        let trimmed = line.trim_start_matches([' ', '\t', '|']);
        trimmed.starts_with("+-o ")
    }

    /// Extract property values from a single block's property dict.
    ///
    /// Each `+-o` node emits its properties between `{` and `}` markers
    /// (sometimes prefixed with `|`). Anything outside those markers is
    /// either the class header line or trailing whitespace, and we ignore
    /// it. Tracking this inner scope means even if a future ioreg format
    /// emits property-shaped lines outside the dict block, they cannot
    /// pollute the device record.
    #[cfg(test)]
    fn parse_bluetooth_block(lines: &[&str]) -> Option<BluetoothDeviceBattery> {
        let mut name = None;
        let mut address = None;
        let mut battery_percent = None;
        let mut transport = None;
        let mut inside_property_dict = false;
        for raw in lines {
            let stripped = raw.trim_start_matches([' ', '|', '\t']);
            let stripped_trimmed = stripped.trim();

            // `{` and `}` delimit the property dict. Some lines are just
            // `{` or `}` by themselves, others are leaf values with those
            // characters embedded — only act on the plain delimiters.
            if stripped_trimmed == "{" {
                inside_property_dict = true;
                continue;
            }
            if stripped_trimmed == "}" {
                inside_property_dict = false;
                continue;
            }
            if !inside_property_dict {
                continue;
            }

            if let Some(value) = extract_string_property(stripped_trimmed, "Product") {
                name = Some(value);
            } else if let Some(value) = extract_string_property(stripped_trimmed, "DeviceAddress") {
                address = Some(value);
            } else if let Some(value) = extract_string_property(stripped_trimmed, "Transport") {
                transport = Some(value);
            } else if let Some(value) = extract_integer_property(stripped_trimmed, "BatteryPercent")
            {
                battery_percent = u8::try_from(value).ok();
            }
        }
        // Built-in HID devices have no battery and would only clutter the
        // list. The internal trackpad reports `Transport = "FIFO"` on Apple
        // Silicon — that's the cleanest filter.
        if matches!(transport.as_deref(), Some("FIFO")) {
            return None;
        }
        let name = name.unwrap_or_else(|| "Unknown device".to_owned());
        let address = address.unwrap_or_default();
        // We only surface devices that report a battery level — users don't
        // want a pile of rows for wired keyboards, docks, etc. that happen
        // to match the HID class.
        battery_percent?;
        let device_type = classify_bluetooth_device(&name);
        Some(BluetoothDeviceBattery {
            name,
            address,
            battery_percent,
            device_type,
        })
    }

    #[cfg(test)]
    fn extract_string_property(line: &str, key: &str) -> Option<String> {
        let prefix = format!("\"{key}\" = \"");
        let rest = line.strip_prefix(&prefix)?;
        let end = rest.rfind('"')?;
        Some(rest[..end].to_owned())
    }

    #[cfg(test)]
    fn extract_integer_property(line: &str, key: &str) -> Option<i64> {
        let prefix = format!("\"{key}\" = ");
        let rest = line.strip_prefix(&prefix)?;
        // Integers are unquoted; a quoted value would be a different key type.
        rest.trim_end_matches(|ch: char| !ch.is_ascii_digit() && ch != '-')
            .parse()
            .ok()
    }

    fn classify_bluetooth_device(name: &str) -> aetower_model::BluetoothDeviceType {
        use aetower_model::BluetoothDeviceType;
        let lowered = name.to_ascii_lowercase();
        if lowered.contains("trackpad") {
            BluetoothDeviceType::Trackpad
        } else if lowered.contains("keyboard") {
            BluetoothDeviceType::Keyboard
        } else if lowered.contains("mouse") || lowered.contains("mickey") {
            BluetoothDeviceType::Mouse
        } else if lowered.contains("airpods")
            || lowered.contains("headphones")
            || lowered.contains("beats")
            || lowered.contains("headset")
        {
            BluetoothDeviceType::Headphones
        } else if lowered.contains("controller")
            || lowered.contains("gamepad")
            || lowered.contains("dualshock")
            || lowered.contains("xbox")
        {
            BluetoothDeviceType::GameController
        } else {
            BluetoothDeviceType::Other
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn registry_values_require_the_expected_cf_type() {
            use core_foundation_sys::{
                dictionary::{
                    CFDictionaryCreate, kCFTypeDictionaryKeyCallBacks,
                    kCFTypeDictionaryValueCallBacks,
                },
                number::kCFBooleanTrue,
            };
            // SAFETY: Create copies the static key bytes. The two one-element
            // arrays point to live CF objects and the dictionary callbacks
            // retain both. The Boolean singleton is borrowed.
            let properties = unsafe {
                let key = CFStringCreateWithCString(
                    kCFAllocatorDefault,
                    c"Whole".as_ptr(),
                    kCFStringEncodingUTF8,
                );
                assert!(!key.is_null());
                let key = OwnedCf(key);
                let dict = CFDictionaryCreate(
                    kCFAllocatorDefault,
                    [key.0.cast()].as_ptr(),
                    [kCFBooleanTrue.cast()].as_ptr(),
                    1,
                    &kCFTypeDictionaryKeyCallBacks,
                    &kCFTypeDictionaryValueCallBacks,
                );
                assert!(!dict.is_null());
                OwnedCf(dict)
            };
            assert!(cf_dictionary_bool(properties.0, "Whole"));
            assert_eq!(cf_dictionary_i32(properties.0, "Whole"), None);
            assert_eq!(cf_dictionary_string(properties.0, "Whole"), None);
            assert!(!cf_dictionary_bool(properties.0, "Absent"));
        }

        #[test]
        fn parses_whole_disk_identifiers() {
            let plist = r#"<?xml version="1.0"?>
<plist version="1.0">
<dict>
    <key>WholeDisks</key>
    <array>
        <string>disk0</string>
        <string>disk1</string>
    </array>
</dict>
</plist>"#;
            assert_eq!(
                parse_whole_disk_identifiers(plist),
                vec!["disk0".to_owned(), "disk1".to_owned()]
            );
        }

        #[test]
        fn accepts_native_physical_whole_disk_identifiers() {
            assert_eq!(
                accept_iomedia_disk_identifier(
                    "APPLE SSD AP0512Z Media",
                    Some("disk0"),
                    Some("GUID_partition_scheme"),
                    true,
                ),
                Some("disk0".to_owned())
            );
            assert_eq!(
                accept_iomedia_disk_identifier(
                    "External USB SSD Media",
                    Some("disk12"),
                    Some("FDisk_partition_scheme"),
                    true,
                ),
                Some("disk12".to_owned())
            );
        }

        #[test]
        fn rejects_native_non_physical_disk_identifiers() {
            assert_eq!(
                accept_iomedia_disk_identifier(
                    "APPLE SSD AP0512Z Media",
                    Some("disk0s1"),
                    Some("GUID_partition_scheme"),
                    false,
                ),
                None
            );
            assert_eq!(
                accept_iomedia_disk_identifier(
                    "AppleAPFSMedia",
                    Some("disk1"),
                    Some("EF57347C-0000-11AA-AA11-00306543ECAC"),
                    true,
                ),
                None
            );
            assert_eq!(
                accept_iomedia_disk_identifier(
                    "Apple Disk Image Media",
                    Some("disk6"),
                    Some("GUID_partition_scheme"),
                    true,
                ),
                None
            );
        }

        /// A realistic plist skeleton used by the disk-parser tests. Takes
        /// an inner SMART body so individual tests can vary the counters
        /// without repeating the surrounding structure.
        fn disk_plist(
            model: &str,
            total_size: u64,
            smart_status: &str,
            smart_body: &str,
        ) -> String {
            format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>IORegistryEntryName</key>
    <string>{model}</string>
    <key>TotalSize</key>
    <integer>{total_size}</integer>
    <key>SMARTStatus</key>
    <string>{smart_status}</string>
    <key>SMARTDeviceSpecificKeysMayVaryNotGuaranteed</key>
    <dict>
{smart_body}
    </dict>
    <key>ParentWholeDisk</key>
    <dict>
        <key>IORegistryEntryName</key>
        <string>SHOULD NOT SHOW UP</string>
        <key>TotalSize</key>
        <integer>999</integer>
    </dict>
</dict>
</plist>"#
            )
        }

        #[test]
        fn parses_disk_info_fields() {
            let plist = disk_plist(
                "APPLE SSD AP0512Z Media",
                500_277_792_768,
                "Verified",
                r#"        <key>PERCENTAGE_USED</key>
        <integer>6</integer>
        <key>AVAILABLE_SPARE</key>
        <integer>100</integer>
        <key>POWER_ON_HOURS_0</key>
        <integer>1807</integer>
        <key>POWER_CYCLES_0</key>
        <integer>199</integer>
        <key>MEDIA_ERRORS_0</key>
        <integer>0</integer>
        <key>TEMPERATURE</key>
        <integer>3021</integer>"#,
            );
            let Some(snapshot) = parse_disk_info("disk0", &plist) else {
                panic!("parse_disk_info returned None");
            };
            assert_eq!(snapshot.device_identifier, "disk0");
            assert_eq!(snapshot.model, "APPLE SSD AP0512Z Media");
            assert_eq!(snapshot.total_size_bytes, 500_277_792_768);
            assert_eq!(snapshot.status, DiskHealthStatus::Healthy);
            assert_eq!(snapshot.percentage_used, Some(6));
            assert_eq!(snapshot.available_spare_percent, Some(100));
            assert_eq!(snapshot.power_on_hours, Some(1807));
            assert_eq!(snapshot.power_cycles, Some(199));
            assert_eq!(snapshot.media_errors, Some(0));
            // 3021 deci-Kelvin = 302.1 K = 28.95°C
            let Some(temp) = snapshot.temperature_celsius else {
                panic!("temperature missing from parsed plist");
            };
            assert!((temp - 28.95).abs() < 0.01, "got {temp}");
        }

        /// Regression: the parser must not leak nested-dict values up to
        /// top-level lookups. Prior to the depth-aware rewrite, scanning
        /// for `IORegistryEntryName` would first hit the nested entry in
        /// `ParentWholeDisk` if it appeared before the top-level copy in
        /// `diskutil` output.
        #[test]
        fn top_level_keys_do_not_collide_with_nested_dict_keys() {
            let plist = disk_plist(
                "APPLE SSD Primary",
                1_000_000_000_000,
                "Verified",
                r#"        <key>PERCENTAGE_USED</key>
        <integer>10</integer>"#,
            );
            let Some(snapshot) = parse_disk_info("disk0", &plist) else {
                panic!("parse_disk_info returned None");
            };
            assert_eq!(
                snapshot.model, "APPLE SSD Primary",
                "top-level IORegistryEntryName must not be shadowed by ParentWholeDisk"
            );
            assert_eq!(
                snapshot.total_size_bytes, 1_000_000_000_000,
                "top-level TotalSize must not be shadowed by the nested 999"
            );
        }

        #[test]
        fn high_percentage_used_escalates_to_warning() {
            let plist = disk_plist(
                "Old SSD",
                512_000_000_000,
                "Verified",
                r#"        <key>PERCENTAGE_USED</key>
        <integer>85</integer>"#,
            );
            let Some(snapshot) = parse_disk_info("disk9", &plist) else {
                panic!("parse_disk_info returned None");
            };
            assert_eq!(snapshot.status, DiskHealthStatus::Warning);
        }

        /// Regression: a plist with no identifying fields at all must be
        /// dropped entirely so we don't render a phantom drive with blank
        /// model and zero size.
        #[test]
        fn parse_disk_info_returns_none_on_empty_fields() {
            let plist = r#"<?xml version="1.0"?>
<plist version="1.0">
<dict>
</dict>
</plist>"#;
            assert!(parse_disk_info("disk99", plist).is_none());
        }

        /// Regression: negative integers in the SMART counters used to be
        /// cast with `as u64`, which wraps `-1` to `u64::MAX` and renders
        /// in the UI as a 584-million-year power-on hours count. They must
        /// now become `None`.
        #[test]
        fn negative_integer_counters_become_none_not_u64_max() {
            let plist = disk_plist(
                "Test Drive",
                100,
                "Verified",
                r#"        <key>POWER_ON_HOURS_0</key>
        <integer>-1</integer>
        <key>POWER_CYCLES_0</key>
        <integer>-2</integer>
        <key>MEDIA_ERRORS_0</key>
        <integer>-3</integer>"#,
            );
            let Some(snapshot) = parse_disk_info("disk0", &plist) else {
                panic!("parse_disk_info returned None");
            };
            assert_eq!(snapshot.power_on_hours, None);
            assert_eq!(snapshot.power_cycles, None);
            assert_eq!(snapshot.media_errors, None);
        }

        /// Regression: NVMe drives under sustained load reach 100-115°C
        /// before Apple flips SMART status to Failing. The previous
        /// `-40..=100°C` clip silently discarded exactly the readings the
        /// user most needs to see.
        #[test]
        fn temperature_up_to_120c_is_accepted() {
            // 3831 deci-Kelvin = 383.1 K = 109.95°C
            let plist = disk_plist(
                "Hot NVMe",
                1_000_000_000,
                "Verified",
                r#"        <key>TEMPERATURE</key>
        <integer>3831</integer>"#,
            );
            let Some(snapshot) = parse_disk_info("disk0", &plist) else {
                panic!("parse_disk_info returned None");
            };
            let Some(temp) = snapshot.temperature_celsius else {
                panic!("temperature must be within the valid NVMe range");
            };
            assert!((temp - 109.95).abs() < 0.01, "got {temp}");
        }

        #[test]
        fn parses_bluetooth_block_with_battery() {
            let ioreg = r#"+-o AppleDeviceManagementHIDEventService  <class ...>
    {
      "Product" = "Magic Keyboard with Touch ID and Numeric Keypad"
      "DeviceAddress" = "38-09-fb-02-17-14"
      "Transport" = "Bluetooth"
      "BatteryPercent" = 42
    }

+-o AppleDeviceManagementHIDEventService  <class ...>
    {
      "Product" = "Apple Internal Keyboard / Trackpad"
      "Transport" = "FIFO"
    }

+-o AppleDeviceManagementHIDEventService  <class ...>
    {
      "Product" = "Mickey"
      "DeviceAddress" = "f8-73-df-c5-93-9f"
      "Transport" = "Bluetooth"
      "BatteryPercent" = 70
    }
"#;
            let devices = parse_bluetooth_devices(ioreg);
            assert_eq!(devices.len(), 2);
            assert_eq!(
                devices[0].name,
                "Magic Keyboard with Touch ID and Numeric Keypad"
            );
            assert_eq!(devices[0].battery_percent, Some(42));
            assert_eq!(
                devices[0].device_type,
                aetower_model::BluetoothDeviceType::Keyboard
            );
            assert_eq!(devices[1].name, "Mickey");
            assert_eq!(devices[1].battery_percent, Some(70));
            // "Mickey" is caught by the mouse heuristic.
            assert_eq!(
                devices[1].device_type,
                aetower_model::BluetoothDeviceType::Mouse
            );
        }

        #[test]
        fn bluetooth_block_without_battery_is_dropped() {
            let ioreg = r#"+-o AppleDeviceManagementHIDEventService  <class ...>
    {
      "Product" = "Dock Station"
      "Transport" = "USB"
    }
"#;
            let devices = parse_bluetooth_devices(ioreg);
            assert!(devices.is_empty());
        }

        /// Regression: a top-level Bluetooth node on Apple Silicon often
        /// has a nested `IOHIDEventServiceUserClient` child. The old
        /// parser only split on column-zero `+-o`, so the child's
        /// property block was glued to the parent. If the child ever
        /// emitted a conflicting `Product` or `BatteryPercent`, the
        /// parent row would silently absorb the wrong value.
        ///
        /// This test uses an indented child whose property looks like
        /// `Product = "WRONG LEAK"` and asserts the parent keeps its
        /// real Product string.
        #[test]
        fn nested_child_device_does_not_leak_into_parent() {
            let ioreg = r#"+-o AppleDeviceManagementHIDEventService  <class ...>
  | {
  |   "Product" = "Magic Mouse"
  |   "DeviceAddress" = "aa-bb-cc-dd-ee-ff"
  |   "Transport" = "Bluetooth"
  |   "BatteryPercent" = 55
  | }
  |
  +-o IOHIDEventServiceUserClient  <class ...>
      {
        "Product" = "WRONG LEAK"
        "BatteryPercent" = 1
      }
"#;
            let devices = parse_bluetooth_devices(ioreg);
            // Parent parsed correctly, with its own values.
            let parent = devices
                .iter()
                .find(|device| device.name == "Magic Mouse")
                .unwrap_or_else(|| panic!("parent device missing: {devices:?}"));
            assert_eq!(parent.battery_percent, Some(55));
            // The nested child has no valid Transport or address, but the
            // key test is that the parent's Product was NOT overwritten
            // to "WRONG LEAK" and its BatteryPercent was NOT overwritten
            // to 1.
            assert_ne!(parent.name, "WRONG LEAK");
            assert_ne!(parent.battery_percent, Some(1));
        }

        /// Regression: `is_ioreg_node_marker` must detect `+-o` at any
        /// indent, not just column zero.
        #[test]
        fn ioreg_marker_detected_at_any_indent() {
            assert!(is_ioreg_node_marker("+-o Foo"));
            assert!(is_ioreg_node_marker("  +-o Foo"));
            assert!(is_ioreg_node_marker("  | +-o Foo"));
            assert!(is_ioreg_node_marker("      | | +-o Foo"));
            assert!(!is_ioreg_node_marker("+foo"));
            assert!(!is_ioreg_node_marker("  \"Key\" = \"Value\""));
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::{BluetoothDeviceBattery, DiskHealthSnapshot, HostEnvironment};

    pub fn read_environment() -> HostEnvironment {
        HostEnvironment::default()
    }

    pub struct ProcessRusageCounters {
        pub wakeups: u64,
        pub energy_nj: u64,
        pub physical_footprint_bytes: u64,
    }

    #[derive(Clone, Copy)]
    pub struct HostVmCounters {
        pub compressed_memory_bytes: u64,
        pub page_size_bytes: u64,
        pub pageins: u64,
        pub pageouts: u64,
        pub swapins: u64,
        pub swapouts: u64,
        pub compressions: u64,
        pub decompressions: u64,
    }

    pub fn process_counters(_pid: u32) -> Option<ProcessRusageCounters> {
        None
    }

    pub fn process_thread_count(_pid: u32) -> Option<u32> {
        None
    }

    #[derive(Clone, Copy)]
    pub struct CoreTicks;

    impl CoreTicks {
        pub fn busy_percent_since(&self, _previous: &CoreTicks) -> f32 {
            0.0
        }
    }

    pub fn per_core_ticks() -> Vec<CoreTicks> {
        Vec::new()
    }

    pub fn core_perflevel_counts() -> (usize, usize) {
        (0, 0)
    }

    pub fn process_cwd(_pid: u32) -> Option<String> {
        None
    }

    pub fn memory_counters() -> Option<HostVmCounters> {
        None
    }

    pub fn sample_disks() -> Vec<DiskHealthSnapshot> {
        Vec::new()
    }

    pub fn sample_bluetooth_devices() -> Vec<BluetoothDeviceBattery> {
        Vec::new()
    }
}

#[cfg(test)]
mod top_level_tests {
    use super::{
        HostVmRates, NetworkInterfaceIdentitySample, ProcessCounterSample, ProcessIdentity,
        ProcessIdentitySample, build_network_interface_snapshots, cache_cwd_if_changed, platform,
        prepare_process_counters, process_counter_slot, process_refresh_kind,
        retain_live_process_metadata,
    };
    use std::collections::{BTreeMap, HashMap, HashSet};
    use std::sync::Arc;
    use sysinfo::{Networks, UpdateKind};

    fn cached_identity(start_time_millis: u64) -> ProcessIdentitySample {
        ProcessIdentitySample {
            start_time_millis,
            identity: Arc::new(ProcessIdentity {
                name: "fixture".to_owned(),
                exe: None,
                cmd: Vec::new(),
                user: None,
            }),
        }
    }

    #[test]
    fn metadata_pruning_keeps_live_identity_and_rejects_reused_or_exited_pids() {
        let current = HashMap::from([(10, 100), (20, 200), (40, 400)]);
        let mut cwd = HashMap::from([(10, "a".into()), (20, "b".into()), (30, "c".into())]);
        let mut identities = HashMap::from([
            (10, cached_identity(100)),
            (20, cached_identity(199)),
            (30, cached_identity(300)),
        ]);
        let original_identity = Arc::clone(&identities[&10].identity);
        let mut lookups = 0;
        retain_live_process_metadata(&mut cwd, &mut identities, |pid| {
            lookups += 1;
            current.get(&pid).copied()
        });
        // CWD retains the existing PID-only behavior; identities must also
        // match start time. Every cached entry needs exactly one lookup.
        assert_eq!(cwd, HashMap::from([(10, "a".into()), (20, "b".into())]));
        assert_eq!(identities.len(), 1);
        assert!(Arc::ptr_eq(&identities[&10].identity, &original_identity));
        assert_eq!(lookups, 6);
    }

    #[test]
    fn unchanged_cwd_keeps_its_allocation_and_changed_values_are_replaced() {
        let mut cache = HashMap::from([(10, "/old".to_owned())]);
        let allocation = cache[&10].as_ptr();
        cache_cwd_if_changed(&mut cache, 10, "/old");
        assert_eq!(cache[&10].as_ptr(), allocation);
        cache_cwd_if_changed(&mut cache, 10, "/new");
        cache_cwd_if_changed(&mut cache, 20, "/other");
        assert_eq!(
            cache,
            HashMap::from([(10, "/new".into()), (20, "/other".into())])
        );
    }

    #[test]
    #[ignore = "manual before/after algorithm benchmark; no timing assertion"]
    fn metadata_cache_pruning_benchmark() {
        for count in [1_000_u32, 5_000, 10_000] {
            let current: HashMap<_, _> = (0..count).map(|pid| (pid, u64::from(pid))).collect();
            let processes: Vec<_> = current.iter().map(|(pid, start)| (*pid, *start)).collect();
            let original: HashMap<_, _> = (0..count + 100)
                .map(|pid| {
                    (
                        pid,
                        cached_identity(u64::from(pid) + u64::from(pid % 17 == 0)),
                    )
                })
                .collect();
            let original_cwd: HashMap<_, _> = (0..count + 100)
                .map(|pid| (pid, format!("/fixture/{pid}")))
                .collect();
            let mut old_elapsed = std::time::Duration::ZERO;
            let mut new_elapsed = std::time::Duration::ZERO;
            for _ in 0..10 {
                let mut old = original.clone();
                let mut old_cwd = original_cwd.clone();
                let mut new = original.clone();
                let mut new_cwd = original_cwd.clone();
                let started = std::time::Instant::now();
                let alive: HashSet<_> = processes.iter().map(|(pid, _)| *pid).collect();
                old_cwd.retain(|pid, _| alive.contains(pid));
                old.retain(|pid, cached| {
                    alive.contains(pid)
                        && processes
                            .iter()
                            .any(|(live, start)| live == pid && *start == cached.start_time_millis)
                });
                old_elapsed += started.elapsed();
                let started = std::time::Instant::now();
                retain_live_process_metadata(&mut new_cwd, &mut new, |pid| {
                    current.get(&pid).copied()
                });
                new_elapsed += started.elapsed();
                let identities = |map: &HashMap<u32, ProcessIdentitySample>| -> BTreeMap<_, _> {
                    map.iter()
                        .map(|(pid, cached)| (*pid, cached.start_time_millis))
                        .collect()
                };
                assert_eq!(old_cwd, new_cwd);
                assert_eq!(identities(&old), identities(&new));
            }
            println!(
                "metadata pruning: processes={count}, runs=10, old_us={}, new_us={}",
                old_elapsed.as_micros(),
                new_elapsed.as_micros()
            );
        }
    }

    #[test]
    fn counter_slots_preserve_live_baselines_and_reject_new_or_reused_pids() {
        let sample = ProcessCounterSample {
            start_time_millis: 100,
            wakeups: 17,
            energy_nj: 1234,
            disk_read_bytes: 55,
            counters_sampled_at: Some(std::time::Instant::now()),
            ..Default::default()
        };
        let mut counters = HashMap::from([(10, sample)]);
        let (previous, slot) = process_counter_slot(&mut counters, 10, 100);
        assert_eq!(previous, Some(sample));
        slot.wakeups = 18;
        assert_eq!(counters[&10].wakeups, 18);
        assert!(process_counter_slot(&mut counters, 10, 101).0.is_none());
        // A new PID can legitimately have a zero start time; the default
        // inserted slot must never be mistaken for an existing baseline.
        assert!(process_counter_slot(&mut counters, 20, 0).0.is_none());
    }

    #[test]
    fn counter_table_prunes_exits_and_releases_excess_capacity() {
        let mut counters: HashMap<_, _> = (0..1000)
            .map(|pid| (pid, ProcessCounterSample::default()))
            .collect();
        let capacity = counters.capacity();
        prepare_process_counters(&mut counters, 2, |pid| pid < 2);
        assert_eq!(counters.len(), 2);
        assert!(counters.capacity() < capacity);
        let slot_address = &counters[&0] as *const _;
        prepare_process_counters(&mut counters, 2, |pid| pid < 2);
        assert_eq!(&counters[&0] as *const _, slot_address);
        prepare_process_counters(&mut counters, 0, |_| false);
        assert_eq!(counters.capacity(), 0);
    }

    #[test]
    fn counter_table_matches_replacement_table_across_process_churn() {
        let mut old = HashMap::<u32, ProcessCounterSample>::new();
        let mut new = old.clone();
        for processes in [
            vec![(10, 100), (20, 200)],
            vec![(10, 100), (20, 201), (30, 0)],
            vec![(30, 0)],
            vec![],
            vec![(10, 100)],
        ] {
            prepare_process_counters(&mut new, processes.len(), |pid| {
                processes.iter().any(|&(live, _)| live == pid)
            });
            let mut next = HashMap::with_capacity(processes.len());
            for (pid, start) in processes {
                let expected = old
                    .get(&pid)
                    .filter(|sample| sample.start_time_millis == start)
                    .copied();
                let (actual, slot) = process_counter_slot(&mut new, pid, start);
                assert_eq!(actual, expected);
                let updated = ProcessCounterSample {
                    start_time_millis: start,
                    wakeups: expected.map_or(1, |sample| sample.wakeups + 3),
                    disk_read_bytes: expected.map_or(0, |sample| sample.disk_read_bytes + 10),
                    ..Default::default()
                };
                *slot = updated;
                next.insert(pid, updated);
            }
            old = next;
            assert_eq!(old, new);
        }
    }

    #[test]
    #[ignore = "manual before/after counter-table benchmark; no timing assertion"]
    fn counter_table_reuse_benchmark() {
        for count in [1_000_u32, 5_000, 10_000] {
            let processes: HashMap<_, _> = (0..count).map(|pid| (pid, u64::from(pid))).collect();
            let original: HashMap<_, _> = processes
                .iter()
                .map(|(&pid, &start)| {
                    (
                        pid,
                        ProcessCounterSample {
                            start_time_millis: start,
                            wakeups: 100,
                            ..Default::default()
                        },
                    )
                })
                .collect();
            let mut old = original.clone();
            let mut new = original;
            let mut old_elapsed = std::time::Duration::ZERO;
            let mut new_elapsed = std::time::Duration::ZERO;
            for tick in 0..2_000 {
                let update = |previous: Option<ProcessCounterSample>, start| ProcessCounterSample {
                    start_time_millis: start,
                    wakeups: previous.map_or(1, |sample| sample.wakeups + 1),
                    ..Default::default()
                };
                let mut run_old = || {
                    let started = std::time::Instant::now();
                    let mut next = HashMap::with_capacity(processes.len());
                    for (&pid, &start) in &processes {
                        let previous = old
                            .get(&pid)
                            .filter(|s| s.start_time_millis == start)
                            .copied();
                        next.insert(pid, update(previous, start));
                        std::hint::black_box(
                            old.get(&pid).is_none_or(|s| s.start_time_millis != start),
                        );
                    }
                    old = next;
                    started.elapsed()
                };
                let mut run_new = || {
                    let started = std::time::Instant::now();
                    prepare_process_counters(&mut new, processes.len(), |pid| {
                        processes.contains_key(&pid)
                    });
                    for (&pid, &start) in &processes {
                        let (previous, slot) = process_counter_slot(&mut new, pid, start);
                        *slot = update(previous, start);
                        std::hint::black_box(previous.is_none());
                    }
                    started.elapsed()
                };
                if tick % 2 == 0 {
                    old_elapsed += run_old();
                    new_elapsed += run_new();
                } else {
                    new_elapsed += run_new();
                    old_elapsed += run_old();
                }
                assert_eq!(old, new);
            }
            println!(
                "counter table: processes={count}, ticks=2000, old_us={}, new_us={}, sample_bytes={}, capacity={}",
                old_elapsed.as_micros(),
                new_elapsed.as_micros(),
                std::mem::size_of::<ProcessCounterSample>(),
                new.capacity()
            );
        }
    }

    #[test]
    fn vm_counter_deltas_become_byte_rates() {
        let previous = platform::HostVmCounters {
            compressed_memory_bytes: 0,
            page_size_bytes: 16_384,
            pageins: 100,
            pageouts: 200,
            swapins: 300,
            swapouts: 400,
            compressions: 500,
            decompressions: 600,
        };
        let current = platform::HostVmCounters {
            pageins: 104,
            pageouts: 202,
            swapins: 301,
            swapouts: 403,
            compressions: 505,
            decompressions: 608,
            ..previous
        };

        let rates = HostVmRates::between(current, previous, 2.0);
        assert_eq!(rates.pagein_bps, 32_768);
        assert_eq!(rates.pageout_bps, 16_384);
        assert_eq!(rates.swapin_bps, 8_192);
        assert_eq!(rates.swapout_bps, 24_576);
        assert_eq!(rates.compression_bps, 40_960);
        assert_eq!(rates.decompression_bps, 65_536);
    }

    /// Regression: the first `collect()` call on a freshly-constructed
    /// `Collector` must not report non-zero per-interface bps. Before
    /// this fix, sysinfo's `received()` returned the delta between the
    /// constructor's initial refresh and the first `collect()` call —
    /// an unknown interval that divided by `TICK_SECONDS` produced a
    /// misleading rate (typically off by a factor of two or more).
    /// With the first-tick seed, all rates must be zero.
    #[test]
    fn first_tick_network_rates_are_seeded_to_zero() {
        let networks = Networks::new_with_refreshed_list();
        // Pull a real interface name so the cache match succeeds, but
        // mirror it as a local `NetworkInterfaceIdentitySample` so the
        // test does not depend on the platform-specific MAC format.
        let cached: Vec<NetworkInterfaceIdentitySample> = networks
            .iter()
            .take(1)
            .map(|(name, _data)| NetworkInterfaceIdentitySample {
                name: name.clone(),
                mac_address: String::new(),
                is_up: true,
            })
            .collect();
        if cached.is_empty() {
            // No interfaces exposed in the test environment; nothing to
            // assert but the code path must still not panic.
            return;
        }

        let snapshots = build_network_interface_snapshots(&networks, &cached, true, 2.0);
        assert_eq!(snapshots.len(), 1);
        assert_eq!(
            snapshots[0].receive_bps, 0,
            "first-tick receive_bps must be zero to avoid the misleading startup rate"
        );
        assert_eq!(
            snapshots[0].send_bps, 0,
            "first-tick send_bps must be zero to avoid the misleading startup rate"
        );
    }

    /// A subsequent tick (first_tick=false) is allowed to report any
    /// non-negative rate. We can't easily assert a specific value
    /// without mocking sysinfo, so this test just verifies the call
    /// does not panic and produces the same number of rows as the
    /// cached metadata.
    #[test]
    fn subsequent_ticks_produce_one_snapshot_per_cached_interface() {
        let networks = Networks::new_with_refreshed_list();
        let cached: Vec<NetworkInterfaceIdentitySample> = networks
            .iter()
            .take(2)
            .map(|(name, _data)| NetworkInterfaceIdentitySample {
                name: name.clone(),
                mac_address: String::new(),
                is_up: false,
            })
            .collect();
        let snapshots = build_network_interface_snapshots(&networks, &cached, false, 2.0);
        assert_eq!(snapshots.len(), cached.len());
    }

    #[test]
    fn discovery_scan_refreshes_memory_and_identity_once() {
        let kind = process_refresh_kind(true, true);
        assert!(kind.cpu());
        assert!(kind.disk_usage());
        assert!(kind.memory());
        assert_eq!(kind.user(), UpdateKind::OnlyIfNotSet);
        assert_eq!(kind.cmd(), UpdateKind::OnlyIfNotSet);
        assert_eq!(kind.exe(), UpdateKind::OnlyIfNotSet);
    }

    #[test]
    fn selective_scan_can_refresh_memory_without_identity() {
        let kind = process_refresh_kind(false, true);
        assert!(kind.cpu());
        assert!(kind.disk_usage());
        assert!(kind.memory());
        assert_eq!(kind.user(), UpdateKind::Never);
    }

    #[test]
    fn selective_scan_without_memory_stays_on_cpu_and_disk_only() {
        let kind = process_refresh_kind(false, false);
        assert!(kind.cpu());
        assert!(kind.disk_usage());
        assert!(!kind.memory());
        assert_eq!(kind.user(), UpdateKind::Never);
    }
}
