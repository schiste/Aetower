use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, TryLockError, mpsc},
    thread,
    time::Duration,
};

use super::{Engine, EngineAccess};
use crate::{AetowerMcpDataSource, MonitorEngine, MonitorEngineDataSource};

// Keep the initial snapshot stable and do not start collection or adapters.
fn monitor() -> MonitorEngine {
    MonitorEngine {
        inner: Arc::new(EngineAccess::new(Engine::new())),
        mcp_server: Default::default(),
        ui_snapshot_cache: Default::default(),
    }
}

#[test]
fn snapshots_complete_while_a_reader_or_ordered_effect_is_paused() {
    fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<Engine>();
    let monitor = monitor();
    let source = MonitorEngineDataSource {
        engine: Arc::clone(&monitor.inner),
    };
    let expected = monitor.latest_snapshot().captured_at_millis;
    assert_ne!(expected, 0);

    for ordered in [false, true] {
        thread::scope(|scope| {
            let (entered, paused) = mpsc::channel();
            let (resume, wait) = mpsc::channel();
            let (done, results) = mpsc::channel();
            let access = &monitor.inner;
            scope.spawn(move || {
                let slow = |engine: &Engine| {
                    entered.send(()).unwrap();
                    wait.recv().unwrap();
                    engine.latest_sequence()
                };
                if ordered {
                    access.with_effect(slow).unwrap();
                } else {
                    let reader = access.read().unwrap();
                    slow(&reader);
                }
            });
            paused.recv().unwrap();
            assert!(matches!(
                access.engine.try_write(),
                Err(TryLockError::WouldBlock)
            ));
            assert_eq!(access.effects.try_lock().is_err(), ordered);
            let ui = &monitor;
            let mcp = &source;
            scope.spawn(move || {
                done.send([
                    ui.latest_snapshot().captured_at_millis,
                    ui.latest_ui_snapshot(10, 4, None).captured_at_millis,
                    mcp.latest_snapshot().unwrap().captured_at_millis,
                ])
                .unwrap();
            });
            // A timeout only bounds a regression. The operation must still be
            // blocked at the channel when all three real snapshot calls return.
            let observed = results.recv_timeout(Duration::from_secs(5));
            resume.send(()).unwrap();
            assert_eq!(observed.unwrap(), [expected; 3]);
        });
    }
}

#[test]
fn ordered_commands_preserve_errors_and_allow_updates_after_unwind() {
    let monitor = monitor();
    let access = &monitor.inner;
    assert_eq!(access.command(|_| Ok(())), "");
    assert_eq!(access.command(|_| Err("failed".to_owned())), "failed");
    let panic = catch_unwind(AssertUnwindSafe(|| {
        access.update(|_| panic!("interrupted effect"));
    }));
    assert!(panic.is_err());
    let mut resumed = false;
    access.update(|_| resumed = true);
    assert!(resumed);
    assert_eq!(access.command(|_| Ok(())), "");
    assert_ne!(monitor.latest_snapshot().captured_at_millis, 0);
    monitor.clear_frontmost_app_state();
}

#[test]
fn poisoned_lifetime_returns_errors_or_safe_defaults_and_still_drops() {
    let monitor = monitor();
    let source = MonitorEngineDataSource {
        engine: Arc::clone(&monitor.inner),
    };
    let panic = catch_unwind(AssertUnwindSafe(|| {
        let _exclusive = monitor.inner.engine.write().unwrap();
        panic!("interrupted shutdown");
    }));
    assert!(panic.is_err());
    let error = "engine lock poisoned";
    assert_eq!(monitor.latest_snapshot().captured_at_millis, 0);
    assert!(monitor.latest_snapshot_if_newer(0).is_none());
    assert!(monitor.load_history_range(0, 1).is_empty());
    assert_eq!(
        monitor
            .history_range_summary_result(0, 1)
            .error_message
            .as_deref(),
        Some(error)
    );
    assert_eq!(
        monitor
            .load_history_page_result(0, 1, None, 1)
            .error_message
            .as_deref(),
        Some(error)
    );
    assert_eq!(source.latest_sequence().unwrap_err(), error);
    assert_eq!(monitor.inner.command(|_| unreachable!()), error);
    monitor.inner.update(|_| unreachable!());
    for text in [
        monitor.export_snapshot_json(),
        monitor.export_diagnostics_json(1),
    ] {
        let value: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(value["error"], error);
    }
    drop(monitor);
}
