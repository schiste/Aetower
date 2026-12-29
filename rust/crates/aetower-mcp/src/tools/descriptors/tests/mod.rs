use super::*;

fn assert_tool_list_matches(operator_actions: bool, expected: &Value) {
    let actual = tool_list_result(operator_actions);
    // Report the first changed schema without dumping both complete registries.
    let tools = expected["tools"].as_array().expect("tool array");
    for (index, tool) in tools.iter().enumerate() {
        assert_eq!(
            &actual["tools"][index], tool,
            "tools/list entry {index} with operator actions enabled={operator_actions}"
        );
    }
    assert!(
        actual == *expected,
        "unexpected tool count or response fields"
    );
}

#[test]
fn tools_list_matches_documented_contract_in_both_modes() {
    let mut expected: Value =
        serde_json::from_str(include_str!("tools-list.json")).expect("tools/list result fixture");
    assert_tool_list_matches(true, &expected);

    // Pin the visibility boundary independently of the descriptor flags.
    let tools = expected["tools"].as_array_mut().expect("tool array");
    let count = tools.len();
    tools.retain(|tool| tool["name"] != "aetower_process_action");
    assert_eq!(tools.len() + 1, count, "expected exactly one guarded tool");
    assert_tool_list_matches(false, &expected);
}

#[test]
#[ignore = "manual offline export for the documented tools/list fixture"]
fn print_tools_list_fixture() {
    println!("\nAETOWER_TOOLS_LIST={}", tool_list_result(true));
}

fn storage_descriptor(suffix: &str) -> &'static ToolDescriptor {
    let name = format!("aetower_storage_{suffix}");
    TOOL_DESCRIPTORS
        .iter()
        .find(|tool| tool.name == name)
        .expect("registered storage tool")
}

#[test]
fn storage_read_schemas_share_refresh_fields_without_expanding_scope() {
    let standard =
        "roots max_depth limit mode refresh background_scan refresh_mode throttle_hint dirty_paths";
    for (name, expected) in [
        ("hygiene", standard),
        ("hygiene_overview", standard),
        ("hygiene_actions", standard),
        (
            "situation",
            "roots limit max_depth mode refresh background_scan refresh_mode throttle_hint dirty_paths",
        ),
        (
            "hygiene_items_page",
            "roots max_depth offset limit mode sort_key sort_descending refresh background_scan refresh_mode throttle_hint dirty_paths",
        ),
        (
            "hygiene_repo_detail",
            "repo_root mode refresh background_scan refresh_mode throttle_hint",
        ),
        ("hygiene_deep_scan", "roots max_depth limit throttle_hint"),
    ] {
        let tool = storage_descriptor(name);
        let actual: Vec<_> = tool
            .properties
            .iter()
            .map(|property| property.name)
            .collect();
        assert_eq!(actual.join(" "), expected, "{name}");
    }

    let detail = storage_descriptor("hygiene_repo_detail");
    assert_eq!(
        detail.definition()["inputSchema"]["required"],
        json!(["repo_root"])
    );
    assert!(
        detail
            .validate_arguments(&json!({"dirty_paths": []}))
            .is_err()
    );
}

#[test]
fn public_storage_limits_and_refresh_defaults_are_tool_specific() {
    for (name, depth, maximum, default) in [
        ("situation", 5, 40, 12),
        ("hygiene", 5, 200, 80),
        ("hygiene_items_page", 5, 10_000, 80),
        ("hygiene_deep_scan", 8, 200, 120),
    ] {
        let tool = storage_descriptor(name).definition();
        let props = &tool["inputSchema"]["properties"];
        assert_eq!(props["max_depth"]["default"], depth, "{name}");
        assert_eq!(props["limit"]["maximum"], maximum, "{name}");
        assert_eq!(props["limit"]["default"], default, "{name}");
        if name != "hygiene_deep_scan" {
            assert_eq!(props["refresh"]["default"], false);
            assert_eq!(props["background_scan"]["default"], false);
            assert_eq!(props["dirty_paths"]["maxItems"], 64);
        }
    }
}

#[test]
fn integer_schema_preserves_signed_bounds_and_omits_unspecified_values() {
    let nice = int("priority", Some(-20), Some(20), None);
    assert_eq!(
        nice.schema,
        json!({"type": "integer", "minimum": -20, "maximum": 20})
    );
    let size = uint("bytes", None, Some(u64::MAX), Some(0));
    assert_eq!(
        size.schema,
        json!({"type": "integer", "maximum": u64::MAX, "default": 0})
    );
}
