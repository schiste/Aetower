use super::*;

fn snapshot(time: u64) -> SystemSnapshot {
    SystemSnapshot {
        captured_at_millis: time,
        sequence: time,
        ..Default::default()
    }
}

#[test]
fn reboot_projection_preserves_cross_page_ties_and_boot_metadata() -> Result<(), String> {
    fn row(time: u64, sequence: u64, id: Option<&str>, boot_time: u64) -> SystemSnapshot {
        let mut row = snapshot(time);
        row.sequence = sequence;
        row.host.boot_session = Some(aetower_model::BootSessionSnapshot {
            boot_id: id.map(str::to_owned),
            boot_time_millis: Some(boot_time),
            previous_shutdown: Some(aetower_model::RebootCauseSnapshot {
                code: Some(format!("cause-{sequence}")),
                ..Default::default()
            }),
            ..Default::default()
        });
        row.entities = (1..=7)
            .map(|index| aetower_model::EntitySnapshot {
                display_name: format!("{sequence}-{index}"),
                ..Default::default()
            })
            .collect();
        row
    }

    let points = collect_history_pages(
        2048,
        |cursor, _| match cursor {
            None => Ok(vec![row(100, 50, Some("A"), 2), row(150, 3, None, 90)]),
            Some(99) => Ok(vec![
                row(10, 2, Some("A"), 1),
                row(100, 50, Some("duplicate"), 3),
                row(100, 1, None, 90),
                row(140, 2, None, 90),
            ]),
            Some(9) => Ok(Vec::new()),
            _ => Err("unexpected cursor".into()),
        },
        RebootPoint::from,
    )?;
    let report = reboot_report_from_points(points, 0, 150, &[]);
    assert_eq!(report.session_count, 2);
    let first = &report.sessions[0];
    assert_eq!(
        (
            first.snapshot_count,
            first.first_sequence,
            first.last_sequence
        ),
        (2, 2, 50)
    );
    assert_eq!(first.boot_time_millis, Some(1));
    let last = &report.sessions[1];
    assert_eq!(
        (last.snapshot_count, last.first_sequence, last.last_sequence),
        (3, 1, 3)
    );
    assert_eq!(
        last.previous_shutdown.as_ref().unwrap().code.as_deref(),
        Some("cause-1")
    );

    assert_eq!(report.boundary_count, 1);
    let edge = &report.boundaries[0];
    assert_eq!(edge.gap_millis, 0);
    assert_eq!(edge.reboot_detected_at_millis, Some(90));
    assert_eq!(edge.before_boot_id.as_deref(), Some("A"));
    assert_eq!(edge.before_boot_time_millis, Some(2));
    assert_eq!(edge.after_boot_id, None);
    assert_eq!(
        edge.previous_shutdown.as_ref().unwrap().code.as_deref(),
        Some("cause-1")
    );
    assert_eq!(
        edge.before_top_entities,
        ["50-1", "50-2", "50-3", "50-4", "50-5"]
    );
    assert_eq!(edge.after_top_entities, ["1-1", "1-2", "1-3", "1-4", "1-5"]);
    Ok(())
}

#[test]
fn each_history_request_only_fetches_the_remaining_budget() -> Result<(), String> {
    for budget in [0, 1, 257, 20_000] {
        let mut remaining = budget;
        let mut newest = 100_000;
        let rows = collect_history_pages(
            budget,
            |cursor, limit| {
                assert_eq!(limit as usize, remaining.min(256));
                assert!(remaining > 0);
                remaining -= limit as usize;
                let end = cursor.unwrap_or(newest);
                newest = end - u64::from(limit);
                Ok((newest..end).map(snapshot).collect())
            },
            HistoryQualityPoint::from,
        )?;
        assert_eq!(remaining, 0);
        assert_eq!(rows.len(), budget);
    }
    Ok(())
}

#[test]
fn short_pages_and_oversized_replies_keep_the_newest_rows_and_ties() -> Result<(), String> {
    let rows = collect_history_pages(
        4,
        |cursor, limit| match (cursor, limit) {
            (None, 4) => Ok(vec![snapshot(100), snapshot(100)]),
            (Some(99), 2) => Ok(vec![snapshot(10), snapshot(20), snapshot(30)]),
            _ => Err("unexpected page".into()),
        },
        |row| row.captured_at_millis,
    )?;
    assert_eq!(rows, [100, 100, 20, 30]);
    Ok(())
}

#[test]
fn stalled_cursors_stop_and_later_page_errors_propagate() {
    let rows = collect_history_pages(5, |_, _| Ok(vec![snapshot(10)]), |row| row.sequence);
    assert_eq!(rows, Ok(vec![10]));
    let failed = collect_history_pages(
        2,
        |cursor, _| match cursor {
            None => Ok(vec![snapshot(10)]),
            Some(_) => Err("page decode failed".into()),
        },
        |row| row.sequence,
    );
    assert_eq!(failed, Err("page decode failed".into()));
}
