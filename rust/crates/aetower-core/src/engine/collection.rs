//! Collection runs on the tick thread. Publish before attempting persistence.

use super::*;
use aetower_persistence::HistoryStore;

impl Engine {
    pub(super) fn tick_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let state = Arc::clone(&self.state);
        let history = Arc::clone(&self.history);
        let adapters = self.adapters.clone();
        let persistence = Arc::clone(&self.persistence);
        let running = Arc::clone(&self.running);
        let diagnostics = self.diagnostics.clone();
        move || {
            let mut collector = Collector::new();
            let mut gpu_sample = aetower_gpu::GpuSample::default();
            // Fans/temps/power are sampled on the slow ~30s cadence but the
            // snapshot is published every tick; hold the last reading so those
            // panels don't flatline to empty (and spam availability toggles)
            // for the ~14 of every 15 ticks between samples, mirroring how
            // gpu_sample already persists.
            let mut sensor_sample = aetower_sensors::SensorSample::default();
            let mut last_gpu_sample_started_at = Instant::now()
                .checked_sub(Duration::from_secs(3600))
                .unwrap_or_else(Instant::now);
            // Availability tracking: one bool per sensor capability so we
            // can emit a DiagnosticsEvent on the transition between
            // "collecting" and "not collecting". `None` is the seeded
            // pre-first-tick state — no event fires on the very first
            // observation, only on subsequent transitions.
            let mut sensor_availability = SensorAvailabilityState::default();
            let mut last_boot_session_key: Option<String> = None;
            let mut host_incident_state =
                BTreeMap::<&'static str, PersistedHostIncidentState>::new();
            let mut mcp_helper_lifecycle = McpHelperLifecycleState::default();
            let mut deferred_history = DeferredHistory::default();

            while running.load(Ordering::SeqCst) {
                let tick_started = Instant::now();
                let captured_at_millis = aet_time::now_millis();
                let (runtime_config, previous_runtime_metrics, collector_defer_reason) =
                    state.lock().collection_tick_context();
                collector
                    .configure(runtime_config.collector_config(collector_defer_reason.is_some()));
                if let Some(reason) = collector_defer_reason {
                    diagnostics.emit(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Info,
                            DiagnosticsSubsystem::Collector,
                            "collector-expensive-sampling-deferred",
                            "Deferred expensive process sampling for this tick under runtime pressure.",
                        )
                        .timestamp_millis(captured_at_millis)
                        .field("reason", reason)
                        .field(
                            "previous_engine_tick_millis",
                            format!("{:.3}", previous_runtime_metrics.engine_tick_millis),
                        )
                        .field(
                            "previous_collect_millis",
                            format!("{:.3}", previous_runtime_metrics.collect_millis),
                        )
                        .field(
                            "previous_self_cpu_percent",
                            format!("{:.3}", previous_runtime_metrics.self_cpu_percent),
                        )
                        .field(
                            "previous_self_wakeups_per_second",
                            format!("{:.3}", previous_runtime_metrics.self_wakeups_per_second),
                        )
                        .build(),
                    );
                }
                diagnostics.emit(
                    DiagnosticsEvent::builder(
                        DiagnosticsLevel::Debug,
                        DiagnosticsSubsystem::Engine,
                        "tick-started",
                        "Engine tick started.",
                    )
                    .timestamp_millis(captured_at_millis)
                    .build(),
                );
                let collect_started = Instant::now();
                let raw = collector.collect();
                let collect_millis = collect_started.elapsed().as_secs_f64() * 1000.0;
                let process_ids = process_id_set(&raw.processes);
                let (mcp_helper_count, stale_mcp_helper_count, oldest_mcp_helper_age_millis) =
                    summarize_mcp_helpers(&raw.processes, captured_at_millis, &process_ids);
                let (frontmost_app_state, capabilities, runtime_lag_metrics) = {
                    let mut guard = state.lock();
                    refresh_adapter_capabilities(&mut guard, &adapters, captured_at_millis);
                    (
                        guard.frontmost_app_state.clone(),
                        guard.capabilities.clone(),
                        guard.runtime_lag_metrics.clone(),
                    )
                };
                // Single HostSnapshot construction — passed to pipeline
                // (which runs identity + attribution + friction internally).
                let mut host = HostSnapshot {
                    cpu_percent: raw.host.cpu_percent,
                    memory_used_bytes: raw.host.memory_used_bytes,
                    memory_total_bytes: raw.host.memory_total_bytes,
                    swap_used_bytes: raw.host.swap_used_bytes,
                    compressed_memory_bytes: raw.host.compressed_memory_bytes,
                    memory_pagein_bps: raw.host.memory_pagein_bps,
                    memory_pageout_bps: raw.host.memory_pageout_bps,
                    memory_swapin_bps: raw.host.memory_swapin_bps,
                    memory_swapout_bps: raw.host.memory_swapout_bps,
                    memory_compression_bps: raw.host.memory_compression_bps,
                    memory_decompression_bps: raw.host.memory_decompression_bps,
                    disk_read_bps: raw.host.disk_read_bps,
                    disk_write_bps: raw.host.disk_write_bps,
                    network_receive_bps: raw.host.network_receive_bps,
                    network_send_bps: raw.host.network_send_bps,
                    wakeups_per_second: raw.host.wakeups_per_second,
                    thermal_state: raw.host.thermal_state,
                    on_battery: raw.host.on_battery,
                    battery_charge_percent: raw.host.battery_charge_percent,
                    battery_health: raw.host.battery_health.clone(),
                    low_power_mode: raw.host.low_power_mode,
                    frontmost_app_name: frontmost_app_state
                        .as_ref()
                        .map(|state| state.app_name.clone()),
                    frontmost_window_title: frontmost_app_state
                        .as_ref()
                        .and_then(|state| state.window_title.clone()),
                    ai_agent_friction: 0.0,
                    ai_agent_count: 0,
                    gpu_percent: gpu_sample.gpu_percent,
                    ane_percent: gpu_sample.ane_percent,
                    gpu_memory_bytes: gpu_sample.gpu_memory_bytes,
                    gpu_temperature_celsius: gpu_sample.gpu_temperature_celsius,
                    fans: sensor_sample.fans.clone(),
                    cpu_temperatures: sensor_sample.cpu_temperatures.clone(),
                    power_readings: sensor_sample.power_readings.clone(),
                    boot_session: raw.host.boot_session.clone(),
                    bluetooth_devices: raw.host.bluetooth_devices.clone(),
                    network_interfaces: raw.host.network_interfaces.clone(),
                    disks: raw.host.disks.clone(),
                    per_core_cpu: raw.host.per_core_cpu.clone(),
                };
                let gpu_interval = runtime_config.gpu_interval(&host);
                let mut gpu_sample_millis = 0.0;
                if last_gpu_sample_started_at.elapsed() >= gpu_interval {
                    let gpu_started = Instant::now();
                    if let Some(sample) = aetower_gpu::sample_gpu() {
                        gpu_sample = sample.clone();
                        diagnostics.emit(
                            DiagnosticsEvent::builder(
                                DiagnosticsLevel::Debug,
                                DiagnosticsSubsystem::Gpu,
                                "gpu-sample-read",
                                "Read a GPU sample.",
                            )
                            .timestamp_millis(captured_at_millis)
                            .field("gpu_percent", sample.gpu_percent)
                            .field("ane_percent", sample.ane_percent)
                            .field("gpu_memory_bytes", sample.gpu_memory_bytes)
                            .build(),
                        );
                    }
                    gpu_sample_millis = gpu_started.elapsed().as_secs_f64() * 1000.0;
                    last_gpu_sample_started_at = Instant::now();
                    host.gpu_percent = gpu_sample.gpu_percent;
                    host.ane_percent = gpu_sample.ane_percent;
                    host.gpu_memory_bytes = gpu_sample.gpu_memory_bytes;
                    host.gpu_temperature_celsius = gpu_sample.gpu_temperature_celsius;

                    // Sample hardware sensors (fans, temperatures, power) on the
                    // same interval; persist for the ticks in between.
                    if let Some(sample) = aetower_sensors::sample_sensors() {
                        sensor_sample = sample;
                        host.fans = sensor_sample.fans.clone();
                        host.cpu_temperatures = sensor_sample.cpu_temperatures.clone();
                        host.power_readings = sensor_sample.power_readings.clone();
                    }
                }

                emit_sensor_availability_transitions(
                    &diagnostics,
                    &mut sensor_availability,
                    &host,
                    captured_at_millis,
                );
                let pipeline_output =
                    run_entity_pipeline(&raw.processes, &host, frontmost_app_state.as_ref());
                let crate::pipeline::EntityPipelineOutput {
                    mut entities,
                    timings: pipeline_timings,
                } = pipeline_output;
                let enrich_started = Instant::now();
                adapters.enrich_entities(&mut entities, &capabilities);
                let enrich_millis = enrich_started.elapsed().as_secs_f64() * 1000.0;

                // Aggregate AI agent friction (mutate in place, no second host).
                let (ai_friction, ai_count) = entities
                    .iter()
                    .filter(|e| matches!(e.entity_kind, aetower_model::EntityKind::AiAgent))
                    .fold((0.0f32, 0u32), |(f, c), e| {
                        (f + e.friction.total_score, c + 1)
                    });
                host.ai_agent_friction = ai_friction;
                host.ai_agent_count = ai_count;

                // Heuristic GPU attribution: macOS has no per-process GPU
                // API, so distribute the host-level `gpu_percent` among AI
                // agent entities proportional to their CPU share. When
                // exactly one agent is running it gets 100% of the host
                // GPU; when several compete, each gets its proportional
                // slice. Non-AI entities keep `estimated_gpu_percent = 0`.
                if host.gpu_percent > 0.0 && ai_count > 0 {
                    let total_ai_cpu: f32 = entities
                        .iter()
                        .filter(|e| matches!(e.entity_kind, aetower_model::EntityKind::AiAgent))
                        .map(|e| e.metrics.cpu_percent)
                        .sum();
                    for entity in entities
                        .iter_mut()
                        .filter(|e| matches!(e.entity_kind, aetower_model::EntityKind::AiAgent))
                    {
                        entity.metrics.estimated_gpu_percent = if total_ai_cpu > 0.0 {
                            // Distribute proportional to CPU share when agents
                            // are doing mixed CPU+GPU work.
                            (entity.metrics.cpu_percent / total_ai_cpu) * host.gpu_percent
                        } else {
                            // Fallback: agents are GPU-active but CPU-idle
                            // (the typical Metal-compute inference pattern).
                            // Distribute equally since we have no better signal.
                            host.gpu_percent / ai_count as f32
                        };
                    }
                }

                // History::update runs on its own mutex, outside `state`, so
                // a slow update (z-score pass, retention bookkeeping,
                // timeline growth) no longer stalls FFI/UI reads that only
                // need `state` for an Arc clone. state_lock_wait_millis and
                // history_update_millis stay separate diagnostics so slow
                // ticks remain attributable.
                let mut runtime_lag_metrics = runtime_lag_metrics;
                runtime_lag_metrics.updated_at_millis = captured_at_millis;
                runtime_lag_metrics.collect_millis = collect_millis as f32;
                runtime_lag_metrics.identity_millis = pipeline_timings.identity_millis as f32;
                runtime_lag_metrics.attribution_millis = pipeline_timings.attribution_millis as f32;
                runtime_lag_metrics.friction_millis = pipeline_timings.friction_millis as f32;
                runtime_lag_metrics.enrich_millis = enrich_millis as f32;
                let history_started = Instant::now();
                let (timeline, host_trend, thermal_forecast) =
                    history
                        .lock()
                        .update(captured_at_millis, &host, &mut entities);
                let history_update_millis = history_started.elapsed().as_secs_f64() * 1000.0;
                let ai_repo_summaries = adapters.ai_repo_summaries();
                let chau7_sessions = adapters.chau7_session_summaries(&entities);
                let resource_cost_rollups = build_resource_cost_rollups(
                    &host,
                    &entities,
                    &ai_repo_summaries,
                    &chau7_sessions,
                );
                let collected = SystemSnapshot {
                    sequence: 0,
                    captured_at_millis,
                    host,
                    host_trend,
                    capabilities: Vec::new(),
                    entities,
                    timeline,
                    ai_repo_summaries,
                    chau7_sessions,
                    resource_cost_rollups,
                    thermal_forecast,
                };
                let state_lock_started = Instant::now();
                let mut guard = state.lock();
                let state_lock_wait_millis = state_lock_started.elapsed().as_secs_f64() * 1000.0;
                let (latest_snapshot, retired) = guard.publish_collected(collected);
                drop(guard);
                drop(retired);
                let sequence = latest_snapshot.sequence;
                let history_millis = history_update_millis + state_lock_wait_millis;
                runtime_lag_metrics.history_millis = history_millis as f32;
                // Surface long state-lock waits as a forensic breadcrumb.
                // Threshold of 500 ms is well above normal (lock should be
                // held only for snapshot publication, microseconds at most).
                // Crossing it means someone held `state` for noticeably long
                // — emitting here gives us a timestamped record we can
                // cross-reference against UI / adapter / telemetry events
                // when chasing the next multi-second-tick incident.
                if state_lock_wait_millis >= 500.0 {
                    diagnostics.emit(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Warn,
                            DiagnosticsSubsystem::Engine,
                            "long-state-lock-wait",
                            "Engine tick waited unusually long for the shared state lock.",
                        )
                        .timestamp_millis(captured_at_millis)
                        .field("wait_millis", format!("{state_lock_wait_millis:.3}"))
                        .field(
                            "history_update_millis",
                            format!("{history_update_millis:.3}"),
                        )
                        .field("entities_processed", latest_snapshot.entities.len())
                        .build(),
                    );
                }
                let entity_count = latest_snapshot.entities.len();
                let target_tick =
                    runtime_config.target_tick(&latest_snapshot.host, &latest_snapshot.entities);
                emit_operator_safe_cadence_if_needed(
                    &diagnostics,
                    latest_snapshot.as_ref(),
                    target_tick,
                    runtime_config.adaptive_cadence,
                );
                emit_boot_session_observed(
                    &diagnostics,
                    latest_snapshot.as_ref(),
                    &mut last_boot_session_key,
                );
                emit_host_incident_snapshots(
                    &diagnostics,
                    latest_snapshot.as_ref(),
                    &mut host_incident_state,
                );
                // Persist snapshot (best-effort, throttled by write_interval).
                // This must stay outside `state.lock()`: persistence clones and
                // enqueues the snapshot, and the writer thread owns the SQLite
                // connection used for the real disk I/O.
                let persist_started = Instant::now();
                let (history_queue_depth, notice) =
                    deferred_history.store_tick(&persistence, &latest_snapshot);
                match notice {
                    HistoryNotice::Quiet => {}
                    HistoryNotice::Busy { deferred_for_millis } => diagnostics.emit(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Warn,
                            DiagnosticsSubsystem::Persistence,
                            "history-store-busy",
                            "Deferred the latest history write because maintenance held the store lock.",
                        )
                        .timestamp_millis(captured_at_millis)
                        .sequence(latest_snapshot.sequence)
                        .field("deferred_snapshot", true)
                        .field("deferred_for_millis", deferred_for_millis)
                        .build(),
                    ),
                    HistoryNotice::Recovered { deferred_age_millis } => diagnostics.emit(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Info,
                            DiagnosticsSubsystem::Persistence,
                            "history-store-recovered",
                            "Flushed a deferred history write after store maintenance released the lock.",
                        )
                        .timestamp_millis(captured_at_millis)
                        .sequence(latest_snapshot.sequence)
                        .field("deferred_age_millis", deferred_age_millis)
                        .field("pending_writes", history_queue_depth)
                        .build(),
                    ),
                }
                let persist_millis = persist_started.elapsed().as_secs_f64() * 1000.0;
                runtime_lag_metrics.persist_millis = persist_millis as f32;
                runtime_lag_metrics.gpu_sample_millis = gpu_sample_millis as f32;
                runtime_lag_metrics.history_queue_depth =
                    history_queue_depth.min(u32::MAX as u64) as u32;
                runtime_lag_metrics.diagnostics_queue_depth =
                    diagnostics.pending_writes().min(u32::MAX as u64) as u32;
                runtime_lag_metrics.mcp_helper_count = mcp_helper_count;
                runtime_lag_metrics.stale_mcp_helper_count = stale_mcp_helper_count;
                runtime_lag_metrics.oldest_mcp_helper_age_millis = oldest_mcp_helper_age_millis;
                if let Some(self_process) = raw.self_process.as_ref() {
                    runtime_lag_metrics.self_cpu_percent = self_process.cpu_percent;
                    runtime_lag_metrics.self_memory_bytes = self_process.memory_bytes;
                    runtime_lag_metrics.self_memory_physical_footprint_bytes =
                        self_process.memory_physical_footprint_bytes;
                    runtime_lag_metrics.self_wakeups_per_second = self_process.wakeups_per_second;
                    runtime_lag_metrics.self_energy_nj_per_s = self_process.energy_nj_per_s;
                }
                runtime_lag_metrics.target_tick_millis = target_tick.as_millis() as f32;
                emit_mcp_helper_lifecycle(
                    &diagnostics,
                    captured_at_millis,
                    sequence,
                    mcp_helper_count,
                    stale_mcp_helper_count,
                    oldest_mcp_helper_age_millis,
                    &mut mcp_helper_lifecycle,
                );
                let with_snapshot_fields = |event: DiagnosticsEventBuilder| {
                    collector_diagnostics(
                        event
                            .field("entity_count", entity_count)
                            .field("process_count", raw.processes.len()),
                        collect_millis,
                        &raw.timings,
                    )
                    .field(
                        "identity_millis",
                        format!("{:.3}", pipeline_timings.identity_millis),
                    )
                    .field(
                        "attribution_millis",
                        format!("{:.3}", pipeline_timings.attribution_millis),
                    )
                    .field(
                        "friction_millis",
                        format!("{:.3}", pipeline_timings.friction_millis),
                    )
                    .field("enrich_millis", format!("{enrich_millis:.3}"))
                    .field("history_millis", format!("{history_millis:.3}"))
                    .field(
                        "state_lock_wait_millis",
                        format!("{state_lock_wait_millis:.3}"),
                    )
                    .field(
                        "history_update_millis",
                        format!("{history_update_millis:.3}"),
                    )
                    .field("persist_millis", format!("{persist_millis:.3}"))
                };
                diagnostics.emit(
                    with_snapshot_fields(
                        DiagnosticsEvent::builder(
                            DiagnosticsLevel::Info,
                            DiagnosticsSubsystem::Engine,
                            "snapshot-published",
                            "Published a new system snapshot.",
                        )
                        .timestamp_millis(captured_at_millis)
                        .sequence(sequence),
                    )
                    .build(),
                );
                let tick_millis = tick_started.elapsed().as_millis();
                runtime_lag_metrics.engine_tick_millis = tick_millis as f32;
                let should_emit_heartbeat = {
                    let guard = state.lock();
                    should_emit_runtime_heartbeat(
                        guard.last_runtime_heartbeat_millis,
                        captured_at_millis,
                    )
                };
                if should_emit_heartbeat {
                    let top_entity = latest_snapshot.entities.first();
                    // Sample the SQLite freelist without waiting on maintenance.
                    // Drop the temporary guard before emitting the heartbeat.
                    let history_freelist_pages = persistence
                        .try_lock()
                        .as_ref()
                        .and_then(|guard| guard.as_ref())
                        .and_then(|store| store.freelist_pages().ok())
                        .unwrap_or(0);
                    diagnostics.emit(
                        collector_diagnostics(
                            DiagnosticsEvent::builder(
                                DiagnosticsLevel::Info,
                                DiagnosticsSubsystem::Engine,
                                "runtime-heartbeat",
                                "Recorded a low-frequency runtime heartbeat.",
                            )
                            .timestamp_millis(captured_at_millis)
                            .sequence(sequence)
                            .field("entity_count", entity_count)
                            .field("process_count", raw.processes.len())
                            .field(
                                "top_entity",
                                top_entity
                                    .map(|entity| entity.display_name.as_str())
                                    .unwrap_or("none"),
                            )
                            .field(
                                "top_friction",
                                format!(
                                    "{:.1}",
                                    top_entity
                                        .map(|entity| entity.friction.total_score)
                                        .unwrap_or(0.0)
                                ),
                            )
                            .field("target_tick_millis", target_tick.as_millis())
                            .field("tick_millis", tick_millis),
                            collect_millis,
                            &raw.timings,
                        )
                        .field("history_queue_depth", history_queue_depth)
                        .field(
                            "diagnostics_queue_depth",
                            diagnostics.pending_writes().min(u32::MAX as u64),
                        )
                        // history_millis lets us watch the History::update cost
                        // on healthy ticks, not just on tick-over-budget. Before
                        // this field was added we were blind to slow growth
                        // until it crossed the budget threshold; with it we can
                        // spot a drift from 50ms to seconds visibly.
                        .field("history_millis", format!("{history_millis:.3}"))
                        .field(
                            "state_lock_wait_millis",
                            format!("{state_lock_wait_millis:.3}"),
                        )
                        .field(
                            "history_update_millis",
                            format!("{history_update_millis:.3}"),
                        )
                        .field("history_freelist_pages", history_freelist_pages)
                        .field("mcp_helper_count", mcp_helper_count)
                        .field("stale_mcp_helper_count", stale_mcp_helper_count)
                        .build(),
                    );
                }
                {
                    let mut guard = state.lock();
                    guard.runtime_lag_metrics = runtime_lag_metrics;
                    if should_emit_heartbeat {
                        guard.last_runtime_heartbeat_millis = captured_at_millis;
                    }
                }
                let is_over_budget = tick_millis > target_tick.as_millis();
                let level = if is_over_budget {
                    DiagnosticsLevel::Warn
                } else {
                    DiagnosticsLevel::Debug
                };
                diagnostics.emit(
                    with_snapshot_fields(
                        DiagnosticsEvent::builder(
                            level,
                            DiagnosticsSubsystem::Engine,
                            if is_over_budget {
                                "tick-over-budget"
                            } else {
                                "tick-completed"
                            },
                            if is_over_budget {
                                "Engine tick exceeded the fast-path budget."
                            } else {
                                "Engine tick completed."
                            },
                        )
                        .timestamp_millis(captured_at_millis)
                        .sequence(sequence)
                        .field("tick_millis", tick_millis),
                    )
                    .build(),
                );
                let elapsed = tick_started.elapsed();
                if elapsed < target_tick {
                    sleep_with_stop(&running, target_tick - elapsed);
                }
            }
        }
    }
}

/// The tick can enqueue snapshots but never needs the store's maintenance API.
trait HistoryWriter {
    fn store_immediately(&mut self, snapshot: &SystemSnapshot);
    fn maybe_store(&mut self, snapshot: &SystemSnapshot);
    fn pending_writes(&self) -> u64;
}

impl HistoryWriter for HistoryStore {
    fn store_immediately(&mut self, snapshot: &SystemSnapshot) {
        HistoryStore::store_immediately(self, snapshot);
    }

    fn maybe_store(&mut self, snapshot: &SystemSnapshot) {
        HistoryStore::maybe_store(self, snapshot);
    }

    fn pending_writes(&self) -> u64 {
        HistoryStore::pending_writes(self)
    }
}

/// Keep a single slot while maintenance owns the store. Its age reflects the
/// newest sample, whereas the busy diagnostic measures the whole contention.
#[derive(Default)]
struct DeferredHistory {
    pending: Option<PendingSnapshot>,
}

struct PendingSnapshot {
    busy_since_millis: u64,
    newest: Arc<SystemSnapshot>,
}

#[derive(Debug, PartialEq, Eq)]
enum HistoryNotice {
    Quiet,
    Busy { deferred_for_millis: u64 },
    Recovered { deferred_age_millis: u64 },
}

impl DeferredHistory {
    /// Return the queue depth and a notice so the caller emits diagnostics
    /// only after the store guard is gone.
    fn store_tick(
        &mut self,
        persistence: &Mutex<Option<impl HistoryWriter>>,
        current: &Arc<SystemSnapshot>,
    ) -> (u64, HistoryNotice) {
        let now = current.captured_at_millis;
        let Some(mut guard) = persistence.try_lock() else {
            let busy_since_millis = self.pending.as_ref().map_or(now, |p| p.busy_since_millis);
            self.pending = Some(PendingSnapshot {
                busy_since_millis,
                newest: Arc::clone(current),
            });
            return (
                1,
                HistoryNotice::Busy {
                    deferred_for_millis: now.saturating_sub(busy_since_millis),
                },
            );
        };
        let Some(store) = guard.as_mut() else {
            return (0, HistoryNotice::Quiet);
        };
        let notice = if let Some(deferred) = self.pending.take() {
            store.store_immediately(&deferred.newest);
            HistoryNotice::Recovered {
                deferred_age_millis: now.saturating_sub(deferred.newest.captured_at_millis),
            }
        } else {
            HistoryNotice::Quiet
        };
        store.maybe_store(current);
        (store.pending_writes(), notice)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use HistoryNotice::{Busy, Quiet, Recovered};
    use Write::{Immediate, Interval};

    #[derive(Debug, PartialEq)]
    enum Write {
        Immediate(u64),
        Interval(u64),
    }

    #[derive(Default)]
    struct RecordingWriter(Vec<Write>);

    impl HistoryWriter for RecordingWriter {
        fn store_immediately(&mut self, snapshot: &SystemSnapshot) {
            self.0.push(Immediate(snapshot.sequence));
        }

        fn maybe_store(&mut self, snapshot: &SystemSnapshot) {
            self.0.push(Interval(snapshot.sequence));
        }

        fn pending_writes(&self) -> u64 {
            self.0.len() as u64
        }
    }

    fn sample(sequence: u64, captured_at_millis: u64) -> Arc<SystemSnapshot> {
        Arc::new(SystemSnapshot {
            sequence,
            captured_at_millis,
            ..SystemSnapshot::default()
        })
    }

    #[test]
    fn maintenance_retains_only_the_newest_sample_and_retries_once_in_order() {
        let persistence = Mutex::new(Some(RecordingWriter::default()));
        let mut history = DeferredHistory::default();
        let first = sample(10, 100);
        let newest = sample(12, 180);
        let maintenance = persistence.lock();
        for (snapshot, deferred_for_millis) in [(&first, 0), (&sample(11, 130), 30), (&newest, 80)]
        {
            assert_eq!(
                history.store_tick(&persistence, snapshot),
                (
                    1,
                    Busy {
                        deferred_for_millis
                    }
                )
            );
        }
        assert_eq!(Arc::strong_count(&first), 1);
        assert_eq!(Arc::strong_count(&newest), 2);
        drop(maintenance);

        let recovered = history.store_tick(&persistence, &sample(13, 200));
        assert_eq!(
            recovered,
            (
                2,
                Recovered {
                    deferred_age_millis: 20
                }
            )
        );
        assert_eq!(Arc::strong_count(&newest), 1);
        assert_eq!(
            history.store_tick(&persistence, &sample(14, 220)),
            (3, Quiet)
        );
        let guard = persistence
            .try_lock()
            .expect("store released before reporting");
        assert_eq!(
            guard.as_ref().unwrap().0,
            [Immediate(12), Interval(13), Interval(14)]
        );
        let next = history.store_tick(&persistence, &sample(15, 250));
        assert_eq!(
            next,
            (
                1,
                Busy {
                    deferred_for_millis: 0
                }
            )
        );
    }

    #[test]
    fn absent_store_reports_zero_and_does_not_consume_a_retry() {
        let mut persistence = Mutex::new(None::<RecordingWriter>);
        let mut history = DeferredHistory::default();
        assert_eq!(history.store_tick(&persistence, &sample(1, 5)), (0, Quiet));
        {
            let _guard = persistence.lock();
            history.store_tick(&persistence, &sample(2, 10));
        }
        assert_eq!(history.store_tick(&persistence, &sample(3, 15)), (0, Quiet));
        *persistence.get_mut() = Some(RecordingWriter::default());
        let retry = history.store_tick(&persistence, &sample(4, 25));
        assert_eq!(
            retry,
            (
                2,
                Recovered {
                    deferred_age_millis: 15
                }
            )
        );
        assert_eq!(
            persistence.get_mut().as_ref().unwrap().0,
            [Immediate(2), Interval(4)]
        );
    }

    #[test]
    fn clock_rollback_saturates_contention_and_recovery_ages() {
        let store = Mutex::new(Some(RecordingWriter::default()));
        let mut history = DeferredHistory::default();
        let lock = store.lock();
        history.store_tick(&store, &sample(1, 30));
        let busy = history.store_tick(&store, &sample(2, 20));
        assert_eq!(
            busy,
            (
                1,
                Busy {
                    deferred_for_millis: 0
                }
            )
        );
        drop(lock);
        let retry = history.store_tick(&store, &sample(3, 10));
        assert_eq!(
            retry,
            (
                2,
                Recovered {
                    deferred_age_millis: 0
                }
            )
        );
    }
}
