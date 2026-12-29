//! Worker constructors capture shared state, leaving every handle with Engine.

use super::*;

impl Engine {
    pub(super) fn adapter_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let state = Arc::clone(&self.state);
        let adapters = self.adapters.clone();
        let running = Arc::clone(&self.running);
        move || {
            while running.load(Ordering::SeqCst) {
                let capabilities = {
                    let guard = state.lock();
                    guard.capabilities.clone()
                };
                let has_live_adapter = capabilities.values().any(|capability| {
                    capability.state == CapabilityState::Granted
                        && matches!(
                            capability.kind,
                            CapabilityKind::ChromiumDebug
                                | CapabilityKind::DockerSocket
                                | CapabilityKind::PrivilegedHelper
                                | CapabilityKind::EndpointSecurity
                                | CapabilityKind::Chau7
                        )
                });
                if !has_live_adapter {
                    sleep_with_stop(&running, ADAPTER_IDLE_SLEEP);
                    continue;
                }
                adapters.refresh_caches(&capabilities);
                sleep_with_stop(&running, ADAPTER_TICK);
            }
        }
    }

    pub(super) fn telemetry_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let state = Arc::clone(&self.state);
        let telemetry = Arc::clone(&self.telemetry);
        let running = Arc::clone(&self.running);
        move || {
            while running.load(Ordering::SeqCst) {
                let (enabled, interval_secs) = {
                    let exporter = telemetry.lock();
                    (
                        exporter.is_enabled(),
                        exporter.config().export_interval_secs,
                    )
                };

                if enabled {
                    let (snapshot, lag_metrics) = {
                        let guard = state.lock();
                        (
                            Arc::clone(&guard.latest_snapshot),
                            guard.runtime_lag_metrics.clone(),
                        )
                    };
                    let _ = telemetry.lock().export(snapshot.as_ref(), &lag_metrics);
                }

                let sleep_for = if enabled {
                    Duration::from_secs(interval_secs as u64)
                } else {
                    TELEMETRY_DISABLED_SLEEP
                };
                sleep_with_stop(&running, sleep_for);
            }
        }
    }

    pub(super) fn history_maintenance_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let state = Arc::clone(&self.state);
        let persistence = Arc::clone(&self.persistence);
        let diagnostics = self.diagnostics.clone();
        let running = Arc::clone(&self.running);
        let maintenance_cancel = Arc::clone(&self.history_maintenance_cancel);
        move || {
            sleep_with_stop(&running, HISTORY_MAINTENANCE_INITIAL_DELAY);
            let mut last_busy_defer_log_millis = 0;
            while running.load(Ordering::SeqCst) {
                if let Some(reason) = history_maintenance_busy_reason(&state) {
                    let now = aet_time::now_millis();
                    if now.saturating_sub(last_busy_defer_log_millis)
                        >= HISTORY_MAINTENANCE_DEFER_LOG_INTERVAL_MILLIS
                    {
                        diagnostics.emit(
                            DiagnosticsEvent::builder(
                                DiagnosticsLevel::Info,
                                DiagnosticsSubsystem::Persistence,
                                "history-maintenance-deferred",
                                "Deferred persisted history maintenance while runtime load was elevated.",
                            )
                            .field("reason", reason)
                            .field(
                                "defer_millis",
                                HISTORY_MAINTENANCE_BUSY_DEFER_INTERVAL.as_millis(),
                            )
                            .build(),
                        );
                        last_busy_defer_log_millis = now;
                    }
                    sleep_with_stop(&running, HISTORY_MAINTENANCE_BUSY_DEFER_INTERVAL);
                    continue;
                }
                let started = Instant::now();
                let policy = default_history_retention_policy();
                let result = if let Some(guard) = persistence.try_lock() {
                    guard.as_ref().map(|store| {
                        store.maintain_with_policy_cancellable(
                            policy,
                            Arc::clone(&maintenance_cancel),
                        )
                    })
                } else {
                    None
                };
                let elapsed_millis = started.elapsed().as_millis();
                // Default cadence is HISTORY_MAINTENANCE_INTERVAL. Only when
                // the post-maintenance store size still exceeds the soft cap
                // do we accelerate to the aggressive interval so the pruner
                // catches up before the warning threshold is reached.
                let mut next_sleep = HISTORY_MAINTENANCE_INTERVAL;
                match result {
                    Some(Ok(report)) => {
                        if report.store_bytes_after > policy.soft_max_store_bytes {
                            next_sleep = HISTORY_MAINTENANCE_AGGRESSIVE_INTERVAL;
                        }
                        if report.cancelled {
                            diagnostics.emit(
                                DiagnosticsEvent::builder(
                                    DiagnosticsLevel::Info,
                                    DiagnosticsSubsystem::Persistence,
                                    "history-maintenance-cancelled",
                                    "Cancelled persisted history maintenance during shutdown.",
                                )
                                .field("elapsed_millis", elapsed_millis)
                                .field("store_bytes_after", report.store_bytes_after)
                                .field("wal_bytes_after", report.wal_bytes_after)
                                .field("pruned_rows", report.pruned_rows)
                                .build(),
                            );
                        } else if elapsed_millis >= 5_000 {
                            diagnostics.emit(
                                DiagnosticsEvent::builder(
                                    DiagnosticsLevel::Warn,
                                    DiagnosticsSubsystem::Persistence,
                                    "history-maintenance-over-budget",
                                    "Persisted history maintenance took longer than expected.",
                                )
                                .field("elapsed_millis", elapsed_millis)
                                .field("store_bytes_after", report.store_bytes_after)
                                .field("wal_bytes_after", report.wal_bytes_after)
                                .field("pruned_rows", report.pruned_rows)
                                .build(),
                            );
                        }
                    }
                    Some(Err(error)) => {
                        diagnostics.emit(
                            DiagnosticsEvent::builder(
                                DiagnosticsLevel::Error,
                                DiagnosticsSubsystem::Persistence,
                                "history-maintenance-failed",
                                "Persisted history maintenance failed.",
                            )
                            .field("error", error)
                            .build(),
                        );
                    }
                    None => {}
                }
                sleep_with_stop(&running, next_sleep);
            }
        }
    }

    pub(super) fn system_marker_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let diagnostics = self.diagnostics.clone();
        let running = Arc::clone(&self.running);
        let system_marker_generation = Arc::clone(&self.system_marker_generation);
        let worker_generation = system_marker_generation
            .fetch_add(1, Ordering::SeqCst)
            .saturating_add(1);
        move || {
            let since_millis =
                last_persisted_system_marker_millis(&diagnostics).unwrap_or_else(|| {
                    aet_time::now_millis().saturating_sub(SYSTEM_MARKER_LOOKBACK_MILLIS)
                });
            ingest_recent_system_markers(
                &diagnostics,
                &running,
                &system_marker_generation,
                worker_generation,
                since_millis,
            );
        }
    }

    // Regression detector: off-tick, reads persisted history, emits
    // Regression timeline events. Deduped per (bundle, kind) for the
    // session so a standing regression isn't re-announced every cycle.
    pub(super) fn regression_worker(&self) -> impl FnOnce() + Send + 'static + use<> {
        let persistence = Arc::clone(&self.persistence);
        let history = Arc::clone(&self.history);
        let running = Arc::clone(&self.running);
        move || {
            sleep_with_stop(&running, REGRESSION_INITIAL_DELAY);
            let mut emitted: std::collections::HashSet<String> = std::collections::HashSet::new();
            while running.load(Ordering::SeqCst) {
                let now = aet_time::now_millis();
                let window_start = now.saturating_sub(REGRESSION_WINDOW_MILLIS);
                // Load without blocking ticks; skip this cycle if the store is busy.
                let downsampled = match persistence.try_lock() {
                    Some(guard) => guard
                        .as_ref()
                        .and_then(|store| {
                            store
                                .load_hourly_range(window_start, now, REGRESSION_MAX_SNAPSHOTS)
                                .ok()
                        })
                        .unwrap_or_default(),
                    None => Vec::new(),
                };
                if !downsampled.is_empty() {
                    let findings = aetower_regression::detect_regressions(&downsampled, now);
                    if !findings.is_empty() {
                        let mut guard = history.lock();
                        for finding in findings {
                            let (kind_key, kind_title) = match finding.kind {
                                aetower_regression::RegressionKind::Memory7dCreep => {
                                    ("memory-creep", "Memory creep")
                                }
                                aetower_regression::RegressionKind::IdleCpuSinceUpdate => {
                                    ("idle-cpu-update", "Idle CPU rose after update")
                                }
                            };
                            let dedup_key = format!("{}:{kind_key}", finding.bundle_id);
                            if emitted.insert(dedup_key) {
                                guard.record_regression(
                                    now,
                                    &finding.bundle_id,
                                    kind_key,
                                    finding.severity,
                                    format!("{}: {kind_title}", finding.display_name),
                                    finding.summary,
                                );
                            }
                        }
                    }
                }
                sleep_with_stop(&running, REGRESSION_INTERVAL);
            }
        }
    }
}
