//! Report builders, grouped by domain.
//!
//! Each submodule contains the `build_*` functions backing a related group
//! of MCP tools.

mod command;
pub(crate) mod diagnostics;
pub(crate) mod export;
mod file_cache;
pub(crate) mod filter;
pub(crate) mod history;
pub(crate) mod persistence;
pub(crate) mod process;
pub(crate) mod repository_scorecard;
pub(crate) mod runtime;
pub(crate) mod snapshot;
pub(crate) mod storage;
