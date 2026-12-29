//! MCP tool handlers, grouped by domain.

use serde_json::Value;

pub(crate) mod descriptors;
pub(crate) mod diagnostics;
pub(crate) mod export;
pub(crate) mod history;
pub(crate) mod process;
pub(crate) mod repository;
pub(crate) mod runtime;
pub(crate) mod snapshot;
pub(crate) mod storage;

/// Keep the report's error code while decoding. The caller adds any domain
/// metadata before wrapping the value once with the MCP response envelope.
fn parse_report_json(json: &str, error_code: &'static str) -> Result<Value, Value> {
    serde_json::from_str(json).map_err(|error| crate::tool_error(format!("{error_code}: {error}")))
}
