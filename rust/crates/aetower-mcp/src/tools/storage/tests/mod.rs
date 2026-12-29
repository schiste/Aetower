use super::*;

#[test]
fn cache_first_tools_keep_distinct_limits_and_flat_wire_fields() {
    let situation: SituationArgs = parse_args(json!({})).expect("situation defaults");
    let page: PageArgs = parse_args(json!({})).expect("page defaults");
    assert_eq!((situation.limit, page.hygiene.limit), (12, 80));
    assert_eq!(page.hygiene.query.max_depth, 5);
    assert_eq!(page.hygiene.query.options.mode, "instant_cached");
    assert_eq!(page.hygiene.query.options.throttle_hint, "normal");
    assert_eq!(page.offset, 0);
    assert_eq!(page.sort_key, "size");
    assert!(page.sort_descending);

    let page: PageArgs = parse_args(json!({
        "roots": ["/repo"], "max_depth": 7, "offset": 3, "limit": 16,
        "sort_key": "path", "sort_descending": false, "background_scan": true,
        "mode": "deep_native", "throttle_hint": "battery", "dirty_paths": ["/repo/build"]
    }))
    .expect("flat page arguments");
    let query = page.hygiene.query;
    assert_eq!(
        (page.offset, page.hygiene.limit, query.max_depth),
        (3, 16, 7)
    );
    assert_eq!(page.sort_key, "path");
    assert!(!page.sort_descending);
    assert_eq!(query.roots, ["/repo"]);
    assert_eq!(query.dirty_paths, ["/repo/build"]);
    assert_eq!(query.options.throttle_hint, "battery");
    assert_eq!(query.options.background_mode(), Some("deep_native"));
}

#[test]
fn refresh_is_opt_in_and_explicit_mode_wins_over_the_read_mode() {
    for (input, expected) in [
        (
            json!({"mode": "deep_native", "refresh_mode": "deep_native"}),
            None,
        ),
        (json!({"refresh": true}), Some("fast_changed_only")),
        (
            json!({"background_scan": true, "mode": "  "}),
            Some("fast_changed_only"),
        ),
        (
            json!({"refresh": true, "mode": " deep_native ", "refresh_mode": " "}),
            Some("deep_native"),
        ),
        (
            json!({"refresh": true, "background_scan": true, "mode": "deep_native",
                "refresh_mode": " forensic_verified "}),
            Some("forensic_verified"),
        ),
    ] {
        let args: HygieneArgs = parse_args(input).expect("refresh arguments");
        assert_eq!(args.query.options.background_mode(), expected);
    }
}

#[test]
fn invalid_shared_options_preserve_invalid_params_errors() {
    for input in [
        json!({"limit": null}),
        json!({"max_depth": -1}),
        json!({"dirty_paths": ["ok", 1]}),
        json!({"background_scan": "true"}),
    ] {
        let Err(error) = parse_args::<PageArgs>(input) else {
            panic!("bad page options must fail");
        };
        assert_eq!(error["code"], -32602);
    }
}

#[test]
fn background_job_augments_both_views_of_one_tool_result() {
    let job = json!({"requested": true, "status": "queued"});
    let result = storage_tool_result(r#"{"cache_status":{"state":"warm"}}"#, Some(job.clone()))
        .expect("cached result");
    let text = result["content"][0]["text"].as_str().expect("text output");
    let parsed: Value = serde_json::from_str(text).expect("JSON text");
    assert_eq!(parsed, result["structuredContent"]);
    assert_eq!(
        parsed,
        json!({"cache_status": {"state": "warm", "background_scan": job}})
    );

    for (error, code) in [
        (
            storage_tool_result("{", None),
            "storage_hygiene_json_failed: ",
        ),
        (
            super::super::parse_report_json("{", "repository_json_failed"),
            "repository_json_failed: ",
        ),
    ] {
        let failure = error.expect_err("malformed report");
        assert_eq!(failure["isError"], true);
        assert!(
            failure["content"][0]["text"]
                .as_str()
                .is_some_and(|text| text.starts_with(code))
        );
    }
}
