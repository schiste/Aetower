//! Test fixtures share the MCP read contract while retaining their data and
//! failure modes. The export tests keep their own strict call-counting mock.
use super::*;

fn example_snapshot() -> SystemSnapshot {
    SystemSnapshot {
        sequence: 1,
        captured_at_millis: 123,
        host: aetower_model::HostSnapshot {
            memory_used_bytes: 15 * 1024 * 1024 * 1024,
            memory_total_bytes: 16 * 1024 * 1024 * 1024,
            compressed_memory_bytes: 7 * 1024 * 1024 * 1024,
            swap_used_bytes: 18 * 1024 * 1024 * 1024,
            wakeups_per_second: 31_000.0,
            ..aetower_model::HostSnapshot::default()
        },
        capabilities: vec![aetower_model::CapabilitySnapshot {
            kind: aetower_model::CapabilityKind::Accessibility,
            state: aetower_model::CapabilityState::Denied,
            health: aetower_model::CapabilityHealth::Degraded,
            detail: "Accessibility has not been granted.".to_owned(),
            last_updated_millis: 123,
        }],
        entities: vec![aetower_model::EntitySnapshot {
            entity_id: "chau7".to_owned(),
            display_name: "Chau7".to_owned(),
            entity_kind: aetower_model::EntityKind::AiAgent,
            metrics: aetower_model::AggregateMetrics {
                cpu_percent: 41.5,
                memory_resident_bytes: 750 * 1024 * 1024,
                wakeups_per_second: 12_000.0,
                process_count: 3,
                ..aetower_model::AggregateMetrics::default()
            },
            friction: aetower_model::FrictionBreakdown {
                total_score: 35.5,
                ..aetower_model::FrictionBreakdown::default()
            },
            components: vec![aetower_model::ComponentSnapshot {
                kind: aetower_model::ComponentKind::AdapterContext,
                title: "Chau7 session".to_owned(),
                detail: "repo context".to_owned(),
                adapter_context: Some(aetower_model::AdapterContextSnapshot {
                    kind: aetower_model::AdapterContextKind::Chau7Session,
                    session_id: Some("rs_1".to_owned()),
                    repo_root: Some("/repo".to_owned()),
                    workspace_path: Some("/repo".to_owned()),
                    app_version: Some("1.4.2".to_owned()),
                    build_sha: Some("abc123def456".to_owned()),
                    build_timestamp: Some("2026-04-14T11:41:49Z".to_owned()),
                    build_channel: Some("dev".to_owned()),
                    ..aetower_model::AdapterContextSnapshot::default()
                }),
                ..aetower_model::ComponentSnapshot::default()
            }],
            recent_change_summary: Some("Recent Chau7 event: waiting input.".to_owned()),
            anomaly_detected: true,
            recommendations: vec![aetower_model::Recommendation {
                title: "Resolve pending agent approval".to_owned(),
                detail: "A Chau7 session is currently blocked waiting for approval.".to_owned(),
                ..Default::default()
            }],
            ..aetower_model::EntitySnapshot::default()
        }],
        timeline: vec![aetower_model::TimelineEvent {
            id: "ev-1".to_owned(),
            timestamp_millis: 120,
            category: aetower_model::TimelineCategory::Anomaly,
            severity: aetower_model::TimelineSeverity::Warning,
            entity_id: Some("chau7".to_owned()),
            title: "Agent blocked on approval".to_owned(),
            detail: "A Chau7 session is waiting for approval.".to_owned(),
        }],
        resource_cost_rollups: vec![aetower_model::ResourceCostRollup {
            scope: aetower_model::ResourceCostScope::Repository,
            id: "repository:/repo".to_owned(),
            label: "repo".to_owned(),
            repository_path: Some("/repo".to_owned()),
            watts: 2.0,
            energy_watt_hours: 1.5,
            dollars: 4.25,
            carbon_grams: 0.72,
            source: "chau7+kernel-energy".to_owned(),
            confidence: 0.8,
            ..aetower_model::ResourceCostRollup::default()
        }],
        ..SystemSnapshot::default()
    }
}

/// A fixture can fail every read, or supply a dataset with narrower failures.
trait Fixture: Send + Sync + 'static {
    fn data(&self) -> Result<Data<'_>, String> {
        Ok(Data::Example)
    }

    fn observe(&self, _counts: (u64, u64, u64)) {}
}

enum Data<'a> {
    Example,
    Process(&'a SystemSnapshot),
    UnreadableHistory,
    History(&'a [SystemSnapshot], HistoryMode<'a>),
}

enum HistoryMode<'a> {
    Paging,
    Reboot(&'a [DiagnosticsEvent]),
}

#[derive(Default)]
pub(crate) struct FakeSource;
impl Fixture for FakeSource {}

pub(crate) struct ProcessSnapshotSource {
    pub(super) snapshot: SystemSnapshot,
}

impl Fixture for ProcessSnapshotSource {
    fn data(&self) -> Result<Data<'_>, String> {
        Ok(Data::Process(&self.snapshot))
    }
}

pub(super) struct BrokenSource;

impl Fixture for BrokenSource {
    fn data(&self) -> Result<Data<'_>, String> {
        Err("engine lock poisoned".to_owned())
    }
}

pub(super) struct HistoryBrokenSource;

impl Fixture for HistoryBrokenSource {
    fn data(&self) -> Result<Data<'_>, String> {
        Ok(Data::UnreadableHistory)
    }
}

pub(super) struct ObservingSource {
    pub(super) observations: Arc<Mutex<Vec<(u64, u64, u64)>>>,
}

impl Fixture for ObservingSource {
    fn observe(&self, counts: (u64, u64, u64)) {
        if let Ok(mut observations) = self.observations.lock() {
            observations.push(counts);
        }
    }
}

pub(super) struct PagingHistorySource {
    pub(super) snapshots: Vec<SystemSnapshot>,
}

impl Fixture for PagingHistorySource {
    fn data(&self) -> Result<Data<'_>, String> {
        Ok(Data::History(&self.snapshots, HistoryMode::Paging))
    }
}

pub(super) struct RebootSource {
    pub(super) snapshots: Vec<SystemSnapshot>,
    pub(super) diagnostics: Vec<DiagnosticsEvent>,
}

impl Fixture for RebootSource {
    fn data(&self) -> Result<Data<'_>, String> {
        Ok(Data::History(
            &self.snapshots,
            HistoryMode::Reboot(&self.diagnostics),
        ))
    }
}

impl Data<'_> {
    fn latest(self) -> Result<SystemSnapshot, String> {
        match self {
            Self::Example | Self::UnreadableHistory => Ok(example_snapshot()),
            Self::Process(snapshot) => Ok(snapshot.clone()),
            Self::History(rows, _) => rows
                .last()
                .cloned()
                .ok_or_else(|| "missing snapshot".to_owned()),
        }
    }
}

impl<T: Fixture> AetowerMcpDataSource for T {
    fn latest_snapshot(&self) -> Result<SystemSnapshot, String> {
        self.data()?.latest()
    }

    fn latest_snapshot_if_newer(
        &self,
        last_sequence: u64,
    ) -> Result<Option<SystemSnapshot>, String> {
        let data = self.data()?;
        if matches!(data, Data::History(_, HistoryMode::Reboot(_))) {
            return Ok(None);
        }
        let latest = data.latest()?;
        Ok((latest.sequence > last_sequence).then_some(latest))
    }

    fn latest_sequence(&self) -> Result<u64, String> {
        Ok(match self.data()? {
            Data::Example | Data::UnreadableHistory => 1,
            Data::Process(snapshot) => snapshot.sequence,
            Data::History(rows, _) => rows.last().map_or(0, |row| row.sequence),
        })
    }

    fn latest_runtime_lag_metrics(&self) -> Result<RuntimeLagMetrics, String> {
        if matches!(self.data()?, Data::History(..)) {
            return Ok(RuntimeLagMetrics::default());
        }
        Ok(RuntimeLagMetrics {
            updated_at_millis: 123,
            target_tick_millis: 2_000.0,
            ..RuntimeLagMetrics::default()
        })
    }

    fn history_range_summary(
        &self,
        start_millis: u64,
        end_millis: u64,
    ) -> Result<HistorySummaryResponse, String> {
        let Data::History(rows, mode) = self.data()? else {
            return Ok(HistorySummaryResponse {
                store_bytes: 1,
                wal_bytes: 2,
                snapshot_count: 3,
                quarantine_count: 0,
                range_count: 2,
                oldest_millis: Some(1),
                newest_millis: Some(2),
                pending_writes: 0,
                store_modified_millis: Some(2),
                wal_modified_millis: Some(2),
            });
        };
        let (count, oldest, newest) = match mode {
            HistoryMode::Paging => {
                let timestamps = rows
                    .iter()
                    .map(|row| row.captured_at_millis)
                    .filter(|time| (start_millis..=end_millis).contains(time));
                (
                    timestamps.clone().count(),
                    timestamps.clone().min(),
                    timestamps.max(),
                )
            }
            HistoryMode::Reboot(_) => (
                rows.len(),
                rows.first().map(|row| row.captured_at_millis),
                rows.last().map(|row| row.captured_at_millis),
            ),
        };
        Ok(HistorySummaryResponse {
            store_bytes: 1,
            wal_bytes: 0,
            snapshot_count: rows.len() as u64,
            quarantine_count: 0,
            range_count: count as u64,
            oldest_millis: oldest,
            newest_millis: newest,
            pending_writes: 0,
            store_modified_millis: newest,
            wal_modified_millis: None,
        })
    }

    fn load_history_page(
        &self,
        start_millis: u64,
        end_millis: u64,
        before_millis_exclusive: Option<u64>,
        limit: u32,
    ) -> Result<Vec<SystemSnapshot>, String> {
        let (rows, mode) = match self.data()? {
            Data::UnreadableHistory => {
                return Err(
                    "bincode envelope deserialize: tag for enum is not valid, found 23".to_owned(),
                );
            }
            Data::History(rows, mode) => (rows, mode),
            sample => return Ok(vec![sample.latest()?]),
        };
        let mut page: Vec<_> = rows
            .iter()
            .filter(|row| {
                (start_millis..=end_millis).contains(&row.captured_at_millis)
                    && before_millis_exclusive.is_none_or(|before| row.captured_at_millis < before)
            })
            .cloned()
            .collect();
        page.sort_by_key(|row| std::cmp::Reverse(row.captured_at_millis));
        match mode {
            HistoryMode::Paging => {
                page.truncate(limit.max(1) as usize);
                page.reverse();
            }
            HistoryMode::Reboot(_) => page.truncate(limit as usize),
        }
        Ok(page)
    }

    fn diagnostics_overview(&self) -> Result<DiagnosticsOverview, String> {
        if matches!(self.data()?, Data::History(..)) {
            return Ok(DiagnosticsOverview::default());
        }
        Ok(DiagnosticsOverview {
            warn_count: 300,
            error_count: 12,
            persisted_events: 32,
            last_error_message: Some("Failed to start local MCP server".to_owned()),
            ..DiagnosticsOverview::default()
        })
    }

    fn query_diagnostics(&self, _query: DiagnosticsQuery) -> Result<Vec<DiagnosticsEvent>, String> {
        Ok(match self.data()? {
            Data::History(_, HistoryMode::Paging) => Vec::new(),
            Data::History(_, HistoryMode::Reboot(events)) => events.to_vec(),
            _ => vec![
                DiagnosticsEvent::builder(
                    DiagnosticsLevel::Info,
                    DiagnosticsSubsystem::Engine,
                    "test",
                    "ok",
                )
                .build(),
            ],
        })
    }

    fn record_mcp_runtime_observation(
        &self,
        total_connections: u64,
        active_client_count: u64,
        total_requests: u64,
    ) {
        self.observe((total_connections, active_client_count, total_requests));
    }
}

#[test]
fn engine_failure_affects_every_read_but_decode_failure_only_affects_pages() -> Result<(), String> {
    let source = BrokenSource;
    let errors = [
        source.latest_snapshot().unwrap_err(),
        source.latest_snapshot_if_newer(1).unwrap_err(),
        source.latest_sequence().unwrap_err(),
        source.latest_runtime_lag_metrics().unwrap_err(),
        source.history_range_summary(1, 2).unwrap_err(),
        source.load_history_page(1, 2, None, 1).unwrap_err(),
        source.diagnostics_overview().unwrap_err(),
        source
            .query_diagnostics(DiagnosticsQuery::default())
            .unwrap_err(),
    ];
    assert!(errors.iter().all(|error| error == "engine lock poisoned"));

    let source = HistoryBrokenSource;
    assert_eq!(source.latest_snapshot()?.sequence, 1);
    assert_eq!(source.history_range_summary(1, 2)?.range_count, 2);
    assert_eq!(source.diagnostics_overview()?.warn_count, 300);
    assert_eq!(
        source.load_history_page(1, 2, None, 1).unwrap_err(),
        "bincode envelope deserialize: tag for enum is not valid, found 23"
    );
    Ok(())
}

#[test]
fn paging_and_reboot_use_distinct_ranges_page_orders_and_limits() -> Result<(), String> {
    let snapshots: Vec<_> = (1..=4)
        .map(|id| test_history_snapshot(id * 10, id))
        .collect();
    let paging = PagingHistorySource {
        snapshots: snapshots.clone(),
    };
    let reboot = RebootSource {
        snapshots,
        diagnostics: FakeSource.query_diagnostics(DiagnosticsQuery::default())?,
    };
    let page = |source: &dyn AetowerMcpDataSource, limit| -> Result<Vec<_>, String> {
        Ok(source
            .load_history_page(10, 40, Some(40), limit)?
            .into_iter()
            .map(|row| row.sequence)
            .collect())
    };
    assert_eq!(page(&paging, 2)?, [2, 3]);
    assert_eq!(page(&reboot, 2)?, [3, 2]);
    assert_eq!(page(&paging, 0)?, [3]);
    assert!(page(&reboot, 0)?.is_empty());
    assert_eq!(paging.history_range_summary(20, 30)?.range_count, 2);
    assert_eq!(reboot.history_range_summary(20, 30)?.range_count, 4);
    assert!(paging.latest_snapshot_if_newer(3)?.is_some());
    assert!(reboot.latest_snapshot_if_newer(3)?.is_none());
    assert_eq!(
        reboot.query_diagnostics(DiagnosticsQuery::default())?[0].event_type,
        "test"
    );
    Ok(())
}

#[test]
fn process_sequence_and_runtime_observations_are_fixture_specific() -> Result<(), String> {
    let source = ProcessSnapshotSource {
        snapshot: test_history_snapshot(10, 37),
    };
    assert_eq!(source.latest_sequence()?, 37);
    assert!(source.latest_snapshot_if_newer(37)?.is_none());
    assert_eq!(source.latest_snapshot_if_newer(36)?.unwrap().sequence, 37);
    assert_eq!(source.load_history_page(0, 20, None, 1)?[0].sequence, 37);
    let observations = Arc::new(Mutex::new(Vec::new()));
    let observer = ObservingSource {
        observations: Arc::clone(&observations),
    };
    observer.record_mcp_runtime_observation(6, 3, 9);
    assert_eq!(observer.latest_sequence()?, FakeSource.latest_sequence()?);
    assert_eq!(*observations.lock().unwrap(), [(6, 3, 9)]);
    Ok(())
}
