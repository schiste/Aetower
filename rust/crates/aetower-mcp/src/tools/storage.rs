//! Local storage hygiene MCP tool handlers.

use serde_json::{Value, json};

use crate::*;

#[derive(Deserialize)]
struct StorageOptions {
    #[serde(default = "default_storage_scan_mode")]
    mode: String,
    #[serde(default)]
    refresh: bool,
    #[serde(default)]
    background_scan: bool,
    #[serde(default)]
    refresh_mode: String,
    #[serde(default = "default_storage_throttle_hint")]
    throttle_hint: String,
}

impl StorageOptions {
    fn background_mode(&self) -> Option<&str> {
        if !(self.refresh || self.background_scan) {
            return None;
        }
        let override_mode = self.refresh_mode.trim();
        if !override_mode.is_empty() {
            return Some(override_mode);
        }
        match self.mode.trim() {
            "" | INSTANT_MODE => Some("fast_changed_only"),
            requested => Some(requested),
        }
    }
}

#[derive(Deserialize)]
struct StorageQuery {
    #[serde(default)]
    roots: Vec<String>,
    #[serde(default = "default_storage_scan_depth")]
    max_depth: usize,
    #[serde(default)]
    dirty_paths: Vec<String>,
    #[serde(flatten)]
    options: StorageOptions,
}

#[derive(Deserialize)]
struct HygieneArgs {
    #[serde(flatten)]
    query: StorageQuery,
    #[serde(default = "default_storage_scan_limit")]
    limit: usize,
}

#[derive(Deserialize)]
struct SituationArgs {
    #[serde(flatten)]
    query: StorageQuery,
    #[serde(default = "default_storage_situation_limit")]
    limit: usize,
}

#[derive(Deserialize)]
struct PageArgs {
    #[serde(flatten)]
    hygiene: HygieneArgs,
    #[serde(default)]
    offset: usize,
    #[serde(default = "default_storage_item_sort_key")]
    sort_key: String,
    #[serde(default = "default_storage_item_sort_descending")]
    sort_descending: bool,
}

impl AetowerMcpServer {
    pub(crate) fn tool_storage_pipeline_debug(&self, arguments: Value) -> Result<Value, Value> {
        #[derive(Deserialize)]
        struct Args {
            #[serde(default)]
            roots: Vec<String>,
        }

        let args: Args = parse_args(arguments)?;
        let json = crate::reports::storage::storage_pipeline_debug_json(args.roots)
            .map_err(|error| tool_error(format!("storage_pipeline_debug_failed: {error}")))?;
        storage_tool_result(&json, None)
    }

    pub(crate) fn tool_storage_situation(&self, arguments: Value) -> Result<Value, Value> {
        let SituationArgs { query, limit } = parse_args(arguments)?;
        let json = crate::reports::storage::storage_situation_json(query.roots.clone(), limit)
            .map_err(|error| tool_error(format!("storage_situation_failed: {error}")))?;
        query.finish(&json, limit)
    }

    pub(crate) fn tool_storage_hygiene(&self, arguments: Value) -> Result<Value, Value> {
        let HygieneArgs { query, limit } = parse_args(arguments)?;
        let json = crate::reports::storage::storage_hygiene_indexed_json(
            query.roots.clone(),
            query.max_depth,
            limit,
        )
        .map_err(|error| tool_error(format!("storage_hygiene_failed: {error}")))?;
        query.finish(&json, limit)
    }

    pub(crate) fn tool_storage_hygiene_overview(&self, arguments: Value) -> Result<Value, Value> {
        let HygieneArgs { query, limit } = parse_args(arguments)?;
        let json = crate::reports::storage::storage_hygiene_overview_json(
            query.roots.clone(),
            query.max_depth,
            &query.options.mode,
        )
        .map_err(|error| tool_error(format!("storage_hygiene_overview_failed: {error}")))?;
        query.finish(&json, limit)
    }

    pub(crate) fn tool_storage_hygiene_actions(&self, arguments: Value) -> Result<Value, Value> {
        let HygieneArgs { query, limit } = parse_args(arguments)?;
        let json = crate::reports::storage::storage_hygiene_actions_json(
            query.roots.clone(),
            query.max_depth,
            limit,
            &query.options.mode,
        )
        .map_err(|error| tool_error(format!("storage_hygiene_actions_failed: {error}")))?;
        query.finish(&json, limit)
    }

    pub(crate) fn tool_storage_hygiene_items_page(&self, arguments: Value) -> Result<Value, Value> {
        let args: PageArgs = parse_args(arguments)?;
        let HygieneArgs { query, limit } = args.hygiene;
        let json = crate::reports::storage::storage_hygiene_items_page_json(
            query.roots.clone(),
            query.max_depth,
            args.offset,
            limit,
            &query.options.mode,
            &args.sort_key,
            args.sort_descending,
        )
        .map_err(|error| tool_error(format!("storage_hygiene_items_page_failed: {error}")))?;
        query.finish(&json, limit)
    }

    pub(crate) fn tool_storage_growth_insights(&self, arguments: Value) -> Result<Value, Value> {
        #[derive(Deserialize)]
        struct Args {
            #[serde(default)]
            roots: Vec<String>,
            #[serde(default = "default_storage_growth_window_days")]
            window_days: u64,
        }

        let args: Args = parse_args(arguments)?;
        let json =
            crate::reports::storage::storage_growth_insights_json(args.roots, args.window_days)
                .map_err(|error| tool_error(format!("storage_growth_insights_failed: {error}")))?;
        storage_tool_result(&json, None)
    }

    pub(crate) fn tool_storage_hygiene_repo_detail(
        &self,
        arguments: Value,
    ) -> Result<Value, Value> {
        #[derive(Deserialize)]
        struct Args {
            repo_root: String,
            #[serde(flatten)]
            options: StorageOptions,
        }

        let Args { repo_root, options } = parse_args(arguments)?;
        let json = crate::reports::storage::storage_hygiene_repo_detail_json(
            repo_root.clone(),
            &options.mode,
        )
        .map_err(|error| tool_error(format!("storage_hygiene_repo_detail_failed: {error}")))?;
        StorageQuery {
            roots: vec![repo_root],
            max_depth: 8,
            dirty_paths: Vec::new(),
            options,
        }
        .finish(&json, 120)
    }

    pub(crate) fn tool_storage_hygiene_deep_scan(&self, arguments: Value) -> Result<Value, Value> {
        #[derive(Deserialize)]
        struct Args {
            #[serde(default)]
            roots: Vec<String>,
            #[serde(default = "default_storage_scan_depth")]
            max_depth: usize,
            #[serde(default = "default_storage_scan_limit")]
            limit: usize,
            #[serde(default = "default_storage_throttle_hint")]
            throttle_hint: String,
        }

        let args: Args = parse_args(arguments)?;
        let json = crate::reports::storage::storage_scan_start_json(
            args.roots,
            args.max_depth,
            args.limit,
            "deep_native",
            &args.throttle_hint,
            Vec::new(),
        )
        .map_err(|error| tool_error(format!("storage_hygiene_deep_scan_failed: {error}")))?;
        storage_tool_result(&json, None)
    }
}

fn storage_tool_result(json: &str, background_scan: Option<Value>) -> Result<Value, Value> {
    let mut value = super::parse_report_json(json, "storage_hygiene_json_failed")?;
    if let Some(background_scan) = background_scan {
        if !value.get("cache_status").is_some_and(Value::is_object) {
            value["cache_status"] = json!({});
        }
        if let Some(cache_status) = value.get_mut("cache_status").and_then(Value::as_object_mut) {
            cache_status.insert("background_scan".to_owned(), background_scan);
        }
    }
    tool_json(value)
}

impl StorageQuery {
    fn finish(self, json: &str, limit: usize) -> Result<Value, Value> {
        let background = self.start_optional_refresh(limit);
        storage_tool_result(json, background)
    }

    fn start_optional_refresh(self, limit: usize) -> Option<Value> {
        let mode = self.options.background_mode()?;
        let job = crate::reports::storage::storage_scan_start_json(
            self.roots,
            self.max_depth,
            limit,
            mode,
            &self.options.throttle_hint,
            self.dirty_paths,
        )
        .and_then(|json| {
            serde_json::from_str::<Value>(&json)
                .map_err(|_| "background scan response was not valid JSON".to_owned())
        });
        // A failed job acknowledgement must not hide a valid cached report.
        Some(match job {
            Ok(mut value) => {
                if let Some(object) = value.as_object_mut() {
                    object.insert("requested".to_owned(), Value::Bool(true));
                }
                value
            }
            Err(error) => json!({
                "requested": true,
                "status": "failed",
                "mode": mode,
                "error_message": error
            }),
        })
    }
}

fn default_storage_scan_depth() -> usize {
    5
}

fn default_storage_scan_limit() -> usize {
    80
}

fn default_storage_situation_limit() -> usize {
    12
}

const INSTANT_MODE: &str = "instant_cached";

fn default_storage_scan_mode() -> String {
    INSTANT_MODE.to_owned()
}

fn default_storage_throttle_hint() -> String {
    "normal".to_owned()
}

fn default_storage_item_sort_key() -> String {
    "size".to_owned()
}

fn default_storage_growth_window_days() -> u64 {
    30
}

fn default_storage_item_sort_descending() -> bool {
    true
}

#[cfg(test)]
mod tests;
