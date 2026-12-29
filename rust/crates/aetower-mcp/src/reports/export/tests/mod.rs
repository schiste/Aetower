use super::*;
use crate::tests::FakeSource;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ExportRead {
    Summary(u64, u64),
    Page(u64, u64, u32),
    Events(u64, usize),
    Overview,
    Lag,
    HistoryEvents,
    RuntimeEvents,
}

use ExportRead::*;

#[derive(Default)]
struct ExportSource {
    reads: Mutex<Vec<ExportRead>>,
    fail: Option<ExportRead>,
}

impl ExportSource {
    fn record(&self, read: ExportRead) -> Result<(), String> {
        self.reads.lock().unwrap().push(read);
        if self.fail == Some(read) {
            return Err("unavailable".into());
        }
        Ok(())
    }

    fn export(&self, options: ExportQueryOptions<'_>) -> Result<Value, String> {
        build_export_query_response(self, FakeSource.latest_snapshot()?, options)
    }
}

impl AetowerMcpDataSource for ExportSource {
    fn latest_snapshot(&self) -> Result<SystemSnapshot, String> {
        panic!("the caller already supplied the snapshot")
    }

    fn latest_snapshot_if_newer(&self, _: u64) -> Result<Option<SystemSnapshot>, String> {
        panic!("export must not refresh the snapshot")
    }

    fn latest_sequence(&self) -> Result<u64, String> {
        panic!("export must not query the latest sequence")
    }

    fn history_range_summary(
        &self,
        start: u64,
        end: u64,
    ) -> Result<HistorySummaryResponse, String> {
        self.record(Summary(start, end))?;
        FakeSource.history_range_summary(start, end)
    }

    fn load_history_page(
        &self,
        start: u64,
        end: u64,
        cursor: Option<u64>,
        limit: u32,
    ) -> Result<Vec<SystemSnapshot>, String> {
        assert_eq!(cursor, None);
        self.record(Page(start, end, limit))?;
        let mut sample = FakeSource.latest_snapshot()?;
        sample.captured_at_millis = end;
        sample.entities[0].metrics.cpu_percent = 12.5;
        Ok(vec![sample])
    }

    fn diagnostics_overview(&self) -> Result<DiagnosticsOverview, String> {
        self.record(Overview)?;
        FakeSource.diagnostics_overview()
    }

    fn latest_runtime_lag_metrics(&self) -> Result<RuntimeLagMetrics, String> {
        self.record(Lag)?;
        FakeSource.latest_runtime_lag_metrics()
    }

    fn query_diagnostics(&self, query: DiagnosticsQuery) -> Result<Vec<DiagnosticsEvent>, String> {
        assert!(query.include_persisted);
        let window = query.since_millis.unwrap();
        let read = match (query.minimum_level, query.search.as_deref()) {
            (None, None) => Events(window, query.limit),
            (Some(DiagnosticsLevel::Info), Some("history"))
                if (window, query.limit) == (10, 64) =>
            {
                HistoryEvents
            }
            (Some(DiagnosticsLevel::Info), None)
                if (window, query.limit) == (10, DEFAULT_RUNTIME_BURST_EVENT_LIMIT) =>
            {
                RuntimeEvents
            }
            _ => panic!("unexpected diagnostics filter"),
        };
        self.record(read)?;
        Ok(Vec::new())
    }
}

fn options(history: bool, health: bool, ai: bool) -> ExportQueryOptions<'static> {
    ExportQueryOptions {
        privacy_tier: ExportPrivacyTier::Full,
        entity_ids: &[],
        start_millis: 10,
        end_millis: 100,
        include_snapshot: true,
        include_history: history,
        include_diagnostics: true,
        include_session_health: health,
        include_ai_runtime_report: ai,
        diagnostics_limit: 3,
        history_limit: 7,
    }
}

#[test]
fn each_section_combination_reads_only_its_inputs_once() {
    for mask in 0..8 {
        let (history, health, ai) = (mask & 1 != 0, mask & 2 != 0, mask & 4 != 0);
        let source = ExportSource::default();
        let result = source.export(options(history, health, ai)).unwrap();
        let mut expected = Vec::new();
        if history {
            expected.extend([Summary(10, 100), Page(10, 100, 7)]);
            assert_eq!(result["history"]["snapshots"][0]["captured_at_millis"], 100);
        }
        expected.push(Events(10, 3));
        if health {
            expected.extend([Overview, Lag]);
            if !history {
                expected.push(Summary(10, 100));
            }
            expected.extend([HistoryEvents, RuntimeEvents]);
        }
        if ai {
            if !history {
                expected.push(Page(10, 100, 7));
            }
            let report = &result["aiRuntimeReport"];
            assert_eq!(report["historyStatus"], "ok");
            assert_eq!(report["historicalGroups"][0]["cpu_percent"], json!([12.5]));
        }
        assert_eq!(result["snapshot"]["captured_at_millis"], 123);
        assert_eq!(result.get("history").is_some(), history);
        assert_eq!(result.get("sessionHealth").is_some(), health);
        assert_eq!(result.get("aiRuntimeReport").is_some(), ai);
        assert_eq!(*source.reads.lock().unwrap(), expected, "mask {mask}");
    }
}

#[test]
fn distinct_requests_keep_their_own_history_window_and_limit() {
    let source = ExportSource::default();
    for (start, end, limit) in [(10, 100, 1), (50, 90, 2)] {
        let mut request = options(true, false, true);
        request.start_millis = start;
        request.end_millis = end;
        request.history_limit = limit;
        let result = source.export(request).unwrap();
        assert_eq!(result["startMillis"], start);
        assert_eq!(result["endMillis"], end);
        assert_eq!(result["history"]["snapshots"][0]["captured_at_millis"], end);
        assert_eq!(
            std::mem::take(&mut *source.reads.lock().unwrap()),
            [
                Summary(start, end),
                Page(start, end, limit),
                Events(start, 3)
            ]
        );
    }
}

#[test]
fn only_optional_ai_history_can_degrade() {
    for (required, failed) in [
        (true, Summary(10, 100)),
        (false, Summary(10, 100)),
        (true, Page(10, 100, 7)),
        (false, Overview),
        (true, RuntimeEvents),
    ] {
        let source = ExportSource {
            fail: Some(failed),
            ..Default::default()
        };
        assert_eq!(
            source.export(options(required, true, true)).unwrap_err(),
            "unavailable"
        );
        assert_eq!(source.reads.lock().unwrap().last(), Some(&failed));
    }
    let source = ExportSource {
        fail: Some(Page(10, 100, 7)),
        ..Default::default()
    };
    let value = source.export(options(false, false, true)).unwrap();
    assert_eq!(value["aiRuntimeReport"]["historyStatus"], "degraded");
    assert_eq!(
        value["aiRuntimeReport"]["historyWarning"],
        "Historical AI runtime trends are temporarily unavailable: unavailable"
    );
    assert_eq!(value["aiRuntimeReport"]["historicalGroups"], json!([]));
}
