use super::*;

fn snapshot(time: u64) -> SystemSnapshot {
    SystemSnapshot {
        captured_at_millis: time,
        sequence: time,
        ..Default::default()
    }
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
