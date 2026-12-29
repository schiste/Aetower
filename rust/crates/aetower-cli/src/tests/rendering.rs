use crate::{table, verbs};
use serde_json::{Value, json};

// Ignore dynamic column widths for content assertions. The last test checks
// the header, widths, alignment and trailing whitespace separately.
fn rows(rendered: &str) -> Vec<String> {
    rendered
        .lines()
        .skip(2)
        .map(|line| line.split_whitespace().collect::<Vec<_>>().join(" "))
        .collect()
}

#[test]
fn top_limits_in_snapshot_order_and_ignores_invalid_badges() {
    let payload = json!({"top_entities": [
        {"display_name":"Editor", "friction":17.8, "cpu_percent":62.4,
         "memory_bytes":1_610_612_736, "badges":["Agent", null, "Build"]},
        {"display_name":"Terminal", "cpu_percent":"missing", "memory_bytes":-1}
    ]});
    assert_eq!(
        rows(&verbs::top(&payload, 1)),
        ["Editor 18 62 1.5 GB Agent, Build"]
    );
    assert_eq!(
        rows(&verbs::top(&payload, 20)),
        ["Editor 18 62 1.5 GB Agent, Build", "Terminal 0 0 0 B",]
    );
    assert_eq!(
        verbs::top(&payload, 0),
        "No entities reported (is the app warming up?)."
    );
}

#[test]
fn top_truncates_by_character_only_after_the_display_limit() {
    let payload = json!({"top_entities": [
        {"display_name":"é".repeat(40), "badges":["b".repeat(32)]},
        {"display_name":"é".repeat(41), "badges":["b".repeat(33)]}
    ]});
    assert_eq!(
        rows(&verbs::top(&payload, 2)),
        [
            format!("{} 0 0 0 B {}", "é".repeat(40), "b".repeat(32)),
            format!("{}… 0 0 0 B {}…", "é".repeat(39), "b".repeat(31)),
        ]
    );
}

#[test]
fn host_distinguishes_io_directions_and_power_source() {
    let payload = json!({"host":{
        "cpu_percent":47.9, "memory_used_bytes":5_368_709_120_u64,
        "memory_total_bytes":8_589_934_592_u64, "swap_used_bytes":524_288,
        "gpu_percent":12.3, "wakeups_per_second":1234.8,
        "disk_read_bps":1536, "disk_write_bps":1023,
        "network_receive_bps":2_097_152, "network_send_bps":1024,
        "thermal_state":"fair", "on_battery":true, "battery_charge_percent":73,
        "ai_agent_count":2
    }});
    assert_eq!(
        verbs::host(&payload),
        concat!(
            "CPU        48%\n",
            "Memory     5.0 GB / 8.0 GB\n",
            "Swap       512.0 KB\n",
            "GPU        12%\n",
            "Wakeups    1235/s\n",
            "Disk       1.5 KB/s read · 1023 B/s write\n",
            "Network    2.0 MB/s down · 1.0 KB/s up\n",
            "Thermal    fair\n",
            "Power      battery 73%\n",
            "AI agents  2",
        )
    );
    let missing = verbs::host(&Value::Null);
    assert!(missing.starts_with("CPU        0%\nMemory     0 B / 0 B\n"));
    assert!(missing.ends_with("Power      AC\nAI agents  0"));
}

#[test]
fn findings_render_optional_recommendations_and_clip_long_text() {
    let payload = json!({"findings":[
        {"severity":"warning","title":"High wakeups","recommendation":"Review timers"},
        {"severity":"info","title":"No pressure","recommendation":null},
        {"severity":"critical","title":"a".repeat(45),"recommendation":"b".repeat(61)}
    ]});
    assert_eq!(
        rows(&verbs::findings(&payload)),
        [
            "warning High wakeups Review timers".to_owned(),
            "info No pressure".to_owned(),
            format!("critical {}… {}…", "a".repeat(43), "b".repeat(59)),
        ]
    );
    assert_eq!(
        verbs::findings(&json!({"findings":null})),
        "No findings — nothing is straining the machine."
    );
}

#[test]
fn alerts_fail_on_any_warning_but_ignore_unrecognized_severities() {
    let mut payload = json!({"alerts":[
        {"severity":"info","category":"wakeups","title":"Wakeups returned to normal"},
        {"severity":"warning","category":"memory-pressure","title":"Memory contention is affecting performance"}
    ]});
    assert_eq!(
        rows(&verbs::alerts(&payload)),
        [
            "info wakeups Wakeups returned to normal",
            "warning memory-pressure Memory contention is affecting performance",
        ]
    );
    for severity in ["warning", "WARN", "Critical", "error", "SeRiOuS"] {
        payload["alerts"][1]["severity"] = json!(severity);
        assert!(verbs::alerts_breached(&payload), "{severity}");
    }
    for severity in [json!("info"), json!("warned"), json!(1), Value::Null] {
        payload["alerts"][1]["severity"] = severity;
        assert!(!verbs::alerts_breached(&payload), "{payload}");
    }
    assert!(!verbs::alerts_breached(&Value::Null));
    assert_eq!(verbs::alerts(&json!({"alerts":[]})), "No active alerts.");
}

#[test]
fn doctor_sorts_capabilities_and_only_flags_diagnostics_persistence_failures() {
    let host = json!({"sequence":42, "capability_states":{
        "FullDiskAccess":"Denied", "Accessibility":"Granted", "DockerSocket":null
    }});
    let mut diagnostics = json!({
        "error_count":3, "warn_count":4, "dropped_events":5,
        "last_error_message":"x".repeat(81), "persistence_error":null
    });
    let report = verbs::doctor(&host, &diagnostics, "/tmp/test.sock");
    assert!(report.starts_with(
        "Socket:   /tmp/test.sock  (reachable)\nEngine:   live · 42 snapshots published\n\n"
    ));
    assert!(report.contains("Accessibility   Granted\nDockerSocket    ?\nFullDiskAccess  Denied"));
    assert!(report.ends_with(&format!(
        "Diagnostics: 3 errors · 4 warnings · 5 dropped events\nLast error:  {}…",
        "x".repeat(79)
    )));
    assert!(!verbs::doctor_unhealthy(&diagnostics));
    diagnostics["persistence_error"] = json!("No space left on device");
    assert!(verbs::doctor_unhealthy(&diagnostics));
    assert!(!verbs::doctor_unhealthy(&Value::Null));
    let empty = verbs::doctor(&json!({"capability_states":{}}), &Value::Null, "socket");
    assert!(empty.ends_with(
        "No capability states reported.\n\nDiagnostics: 0 errors · 0 warnings · 0 dropped events"
    ));
    assert!(!verbs::doctor(&Value::Null, &Value::Null, "socket").contains("capability"));
}

#[test]
fn repositories_limit_rows_and_distinguish_lazy_clean_and_dirty_states() {
    let payload = json!({"repository_inventory":[
        {"repo_name":"app","git_branch":"main","git_dirty_status":"dirty",
         "git_dirty_file_count":3,"agent_readiness_status":"ready","clone_group_count":2},
        {"repo_name":"tests","git_branch":"stable","git_dirty_status":"clean","clone_group_count":1},
        {"repo_name":"lazy","git_dirty_status":"not_checked_lazy","git_dirty_file_count":null},
        {"repo_name":"offline","git_dirty_status":"unavailable"},
        {"repo_name":"empty"}
    ]});
    assert_eq!(
        rows(&verbs::repos(&payload, 1)),
        ["app main dirty (3) ready 2"]
    );
    assert_eq!(
        rows(&verbs::repos(&payload, 5)),
        [
            "app main dirty (3) ready 2",
            "tests stable clean",
            "lazy —",
            "offline unavailable",
            "empty —",
        ]
    );
    assert_eq!(
        verbs::repos(&payload, 0),
        "No repositories discovered under the scanned roots."
    );
}

#[test]
fn storage_reports_available_space_cache_refresh_and_physical_offenders() {
    let payload = json!({
        "volume_states":[
            {"path":"/Volumes/Data", "free_now_bytes":1024, "available_bytes":2048, "total_bytes":8192},
            {"path":"", "free_now_bytes":4096, "available_bytes":512, "total_bytes":16384}
        ],
        "cache_status":{"source":"persistent_index","stale":true,"partial":false,
            "confidence":"low","background_scan":{"job_id":"scan-7","status":"running"}},
        "summary":{"inventory_size_bytes":15360,"safely_reclaimable_now_bytes":1024,
            "maybe_reclaimable_bytes":2048,"review_required_bytes":4096,
            "dangerous_user_data_bytes":8192,"item_count":4},
        "top_offenders":[
            {"path":"/build","cleanup_tier":"review","physical_bytes":4096,"stale":true},
            {"path":"/cache","cleanup_tier":"safe","physical_bytes":1024,"stale":false}
        ]
    });
    let output = verbs::storage(&payload);
    let (summary, offenders) = output.split_once("\n\n").expect("storage table");
    assert_eq!(
        summary,
        concat!(
            "Volume /Volumes/Data: 2.0 KB free of 8.0 KB\n",
            "Volume /: 4.0 KB free of 16.0 KB\n",
            "Cache: persistent_index · stale yes · partial no · low confidence\n",
            "Refresh: scan-7 running\n",
            "Inventory: 15.0 KB across 4 items · Safe now: 1.0 KB · Maybe: 2.0 KB · ",
            "Review: 4.0 KB · Dangerous/user data: 8.0 KB",
        )
    );
    assert_eq!(
        rows(offenders),
        ["/build review 4.0 KB yes", "/cache safe 1.0 KB no"]
    );
}

#[test]
fn storage_prefers_hygiene_tiers_and_handles_partial_refresh_acknowledgements() {
    let mut payload = json!({
        "summary":{"largest_item_path":"/build","largest_item_bytes":1_048_576},
        "cache_status":{"source":"live_scan","partial":true,"background_scan":{"status":"failed"}},
        "cleanup_tiers":[{"label":"Safe now","item_count":3,"bytes":1536}],
        "top_offenders":[{"path":"ignored"}]
    });
    let output = verbs::storage(&payload);
    assert!(output.starts_with("Cache: live_scan · stale no · partial yes · unknown confidence\nRefresh: background-scan failed\n"));
    let (summary, tiers) = output.split_once("\n\n").expect("cleanup table");
    assert!(summary.ends_with("(largest: /build, 1.0 MB)"));
    assert_eq!(rows(tiers), ["Safe now 3 1.5 KB"]);
    payload["cache_status"]["background_scan"] = json!({"job_id":"scan-8"});
    assert!(verbs::storage(&payload).contains("Refresh: scan-8 requested\n"));
    payload["cache_status"]["background_scan"] = json!({});
    assert!(!verbs::storage(&payload).contains("Refresh:"));
    assert_eq!(
        verbs::storage(&Value::Null),
        concat!(
            "Inventory: 0 B across 0 items · Safe now: 0 B · Maybe: 0 B · Review: 0 B · ",
            "Dangerous/user data: 0 B\n\nNo cached storage offenders found.",
        )
    );
}

#[test]
fn tools_count_advertised_entries_and_truncate_descriptions() {
    let payload = json!({"tools":[
        {"name":"aetower_host_summary","description":"Report host activity"},
        {"name":"aetower_storage_situation","description":"x".repeat(77)}
    ]});
    let output = verbs::tools(&payload);
    let (catalog, count) = output.split_once("\n\n").expect("tool count");
    assert_eq!(
        rows(catalog),
        [
            "aetower_host_summary Report host activity".to_owned(),
            format!("aetower_storage_situation {}…", "x".repeat(75)),
        ]
    );
    assert_eq!(count, "2 tools available.");
    assert_eq!(
        verbs::tools(&json!({})),
        "No tools advertised.\n\n0 tools available."
    );
}

#[test]
fn table_uses_character_width_and_trims_ragged_rows() {
    let columns = [table::Column::left("ID"), table::Column::right("N")];
    let cells = [
        vec!["café".to_owned(), "7".to_owned(), "extra".to_owned()],
        vec!["B".to_owned(), "12".to_owned()],
        vec!["C".to_owned()],
    ];
    assert_eq!(
        table::render(&columns, &cells, "empty"),
        "ID     N\n────  ──\ncafé   7\nB     12\nC"
    );
}
