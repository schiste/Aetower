# Aetower local MCP server

Aetower's local MCP server lets agents inspect live snapshots, history,
processes, repositories, storage, and diagnostics. Keep Aetower.app running
while the client is connected.

## What it exposes

By default, `tools/list` returns 49 tools. The [MCP tool reference](mcp-tools.md)
documents the 48 read-only tools. The [operator-action approval flow](#operator-action-approval-flow)
covers the guarded `aetower_process_action` tool. Turning off operator
actions in Settings hides only that tool. Clients can still read
`aetower_process_action_history`.

## Runtime model

The app runs the [MCP server](../rust/crates/aetower-mcp/src/lib.rs) against
its live engine. The [stdio proxy](../rust/crates/aetower-mcp/src/main.rs)
forwards JSON-RPC requests to the app's Unix socket. The default path is

```text
~/.aetower/mcp.sock
```

If you set `AETOWER_MCP_SOCKET_PATH` for the app, pass that same path to
the proxy. It takes exactly one argument, the socket path. It exits when
the socket is unreachable or the app closes the connection.

## Run locally

Build the debug proxy from the repository root.

```sh
sh scripts/build-rust.sh
```

Start Aetower.app, then launch the proxy with the socket path.

```sh
sh scripts/run-aetower-mcp.sh "${AETOWER_MCP_SOCKET_PATH:-$HOME/.aetower/mcp.sock}"
```

The wrapper uses `rust/target/debug/aetower-mcp` by default. Set
`AETOWER_MCP_BIN` to use another build. The proxy shares the app's collector.

## Discovery smoke test

Use the smoke script when an agent says "Aetower is running but `/mcp` cannot
see it". It validates the proxy path, optionally handshakes with the live app
socket, and can verify Claude CLI or Codex registration without starting a
second engine:

```sh
sh scripts/mcp-discovery-smoke.sh
sh scripts/mcp-discovery-smoke.sh --require-live
sh scripts/mcp-discovery-smoke.sh --check-claude
sh scripts/mcp-discovery-smoke.sh --check-codex
```

The live check talks to `AETOWER_MCP_SOCKET_PATH` when set, otherwise
`~/.aetower/mcp.sock`. The Claude check expects `claude mcp get aetower` to
point at the same `aetower-mcp` helper. The Codex check expects
`~/.codex/config.toml` to contain a `[mcp_servers.aetower]` block with that
helper as `command`.

## Example MCP client config

Replace `/Users/you` with your absolute home directory. A client launching
the helper directly may pass a literal `~` or `$HOME` without expanding it.

```json
{
  "mcpServers": {
    "aetower": {
      "command": "/Applications/Aetower.app/Contents/Helpers/aetower-mcp",
      "args": ["/Users/you/.aetower/mcp.sock"]
    }
  }
}
```

Aetower does not register local AI clients automatically by default. The
first-run Settings flow offers one-click registration for supported Claude and
Codex clients, and other AI clients require manual setup unless they expose a
stable writable MCP config file.

## Tool behavior

`aetower_current_snapshot` returns the full live snapshot and accepts:

- `last_sequence`
- `entity_limit`

`aetower_top_findings` and `aetower_host_alerts` provide ranked machine-level
operator context so agents do not have to rebuild urgency heuristics from raw
host counters.

`aetower_investigation_bundle` returns a focused crash/freeze bundle for a
time window: current host alerts, top findings, recent changes, diagnostics,
history diff, selected entity IDs, and optional process trees. This is the
preferred first call after a freeze, crash, reboot, or major pressure spike.

`aetower_diff_snapshots` compares two persisted time points and returns host
and per-entity deltas. When the comparison crosses a reboot boundary it also
surfaces boot-session metadata and previous-shutdown context.

`aetower_reboot_report` summarizes detected boot-session boundaries, recent
pre-reboot incident snapshots, and correlated sleep/wake/panic markers across
the requested time range.

`aetower_explain_anomalies` explains why a current entity looks unusual by
calling out the strongest changed metrics and the most relevant recent events.

`aetower_entity_process_tree` returns the per-process tree for one entity,
including subtree burden and expansion reasons.

`aetower_entity_group_tree` returns a grouped entity-family view using shared
runtime session, repo, workspace, grouping, and launcher context.

`aetower_ai_runtime_report` returns the AI-runtime operator surface directly:
burden leaders, runtime groups, approval queue, delegated-session counts,
recent changes, recent persisted history trends, and AI-specific
recommendations. When the Chau7 adapter publishes build identity, runtime
groups also expose optional `chau7_build` metadata.

Raw snapshot/entity tools surface the same optional Chau7 build fields on
`adapter_context` for `chau7-session` components:
- `app_version`
- `build_sha`
- `build_timestamp`
- `build_channel`

`aetower_recent_changes` summarizes the recent timeline and entity change feed.

`aetower_capability_status` gives operator-grade permission and adapter state
labels.

`aetower_history_page` is paged and returns snapshots in chronological order.
Use `next_before_millis_exclusive` from the response to fetch the next older
page without overlapping the current page.

`aetower_history_store_health` surfaces persisted store size, WAL size,
quarantine count, thresholds, and recent history diagnostics.

`aetower_history_data_quality` checks persisted snapshot ordering and coverage:
gaps, duplicate timestamps, sequence regressions, boot-boundary count, and
coverage ratio for a requested window. `aetower_history_store_health` embeds
the same quality report when it can load the relevant history page.

`aetower_memory_breakdown` asks the running app to collect a `vmmap`-style
memory region breakdown for one entity. The response now distinguishes
`resident_bytes` from `physical_footprint_bytes` when macOS task-footprint
data is available, and includes a short `memory_metric_note` explaining the
difference.

`aetower_profile_entity` asks the running app to run a short sampled profile
for one entity and summarize hot threads, queues, and stacks.

`aetower_wakeup_attribution` asks the running app for a sampled wakeup
attribution report by thread, queue, and dominant sampled cause. It is
explicitly heuristic, not kernel-exact wakeup accounting.

`aetower_diagnostics_summary` groups recent or persisted diagnostics by
subsystem, event type, and level. Use it before `aetower_query_diagnostics`
when an agent needs to identify repeated noise, dominant failure categories, or
the event types worth drilling into.

`aetower_query_diagnostics` accepts the same filter fields Aetower already uses
internally:

- `limit`
- `minimum_level`
- `subsystem`
- `search`
- `since_millis`
- `include_persisted`

`aetower_support_bundle_manifest` previews what a privacy-tiered support bundle
would include before exporting anything.

`aetower_recommendations` returns structured remediation guidance derived from
host load, history health, diagnostics, and entity recommendations.

`aetower_session_health` returns a merged health view across runtime lag,
diagnostics, history store, capabilities, host load, and MCP state.

`aetower_export_query` returns a scoped, privacy-tiered export payload directly
to the agent without writing any files. It also accepts
`include_ai_runtime_report` when the caller wants the grouped AI-runtime view
embedded in the export payload.

## Storage reads and background jobs

For an indexed read with background verification, omit `mode` and pass
`refresh: true` and `refresh_mode: "forensic_verified"`. For example, use
these `tools/call` parameters.

```json
{
  "name": "aetower_storage_hygiene_overview",
  "arguments": {
    "roots": ["~/Projects"],
    "refresh": true,
    "refresh_mode": "forensic_verified"
  }
}
```

The [storage handlers](../rust/crates/aetower-mcp/src/tools/storage.rs)
read the report before requesting a refresh. Inspect
`result.structuredContent.cache_status.background_scan` for the job
acknowledgement or a refresh error. A failed refresh can still return a
valid cached report. The overview reads with a fixed limit of 40 and
returns up to 12 items. Its `limit` argument applies to the refresh.

An explicit `mode: "forensic_verified"` can walk the filesystem
synchronously for `aetower_storage_hygiene_overview`,
`aetower_storage_hygiene_actions`, `aetower_storage_hygiene_items_page`
and `aetower_storage_hygiene_repo_detail`, even when `refresh` is true.
The [projection code](../rust/crates/aetower-mcp/src/reports/storage/projection.rs)
passes that read mode to the [verification report](../rust/crates/aetower-mcp/src/reports/storage/report.rs).

`aetower_storage_hygiene_deep_scan` starts or joins a `deep_native`
background job. A successful response contains
`result.structuredContent.job_id` and `result.structuredContent.status`.
The call returns job status immediately. Use a later indexed read for
updated results.

**Deep scan defaults differ.** The [advertised schema](../rust/crates/aetower-mcp/src/tools/descriptors.rs)
lists `max_depth: 8` and `limit: 120`. The [handler](../rust/crates/aetower-mcp/src/tools/storage.rs)
uses `max_depth: 5` and `limit: 80` for fields omitted from the request.
Pass both explicitly to get consistent behavior across clients that may
or may not insert schema defaults.

## Operator-action approval flow

`aetower_process_action` requires a preview followed by a separate request
to execute the approved operation.

1. Pass the required `pid` and `action` with `dry_run: true` (the default).
2. Confirm that the returned target set and stable identities are the intended
   targets. A preview with visible, stable targets returns a short-lived,
   one-time `approval_token` bound to that action and target set. Stop if
   the preview omits the token.
3. Repeat the request with `dry_run: false` and the token. Aetower re-reads
   process state, rejects PID reuse or process-tree drift, and shows a native
   macOS confirmation dialog before sending a signal or changing priority.

Both MCP and the macOS UI require native operator consent. Only the approved
plan authorizes execution. The MCP schema excludes `expected_targets` and
`privileged_helper_approved`. Neither field can grant approval.

## Verify the tool reference offline

The [descriptor tests](../rust/crates/aetower-mcp/src/tools/descriptors/tests/mod.rs)
compare both visibility modes with the saved `tools/list` result. Run them
from the repository root with the locked Rust dependencies available locally.

```sh
cargo test --offline --locked --manifest-path rust/Cargo.toml -p aetower-mcp --lib tools::descriptors::tests -- --test-threads=1
python3 scripts/generate-mcp-tools-doc.py --check
```

After an intentional descriptor change, print the full result with the
guarded action included. This command reads the registry offline and writes
JSON to stdout without changing the fixture or invoking any MCP tool.

```sh
cargo test --offline --locked --manifest-path rust/Cargo.toml -p aetower-mcp \
  --lib tools::descriptors::tests::print_tools_list_fixture \
  -- --exact --ignored --nocapture --test-threads=1 \
  | sed -n 's/^AETOWER_TOOLS_LIST=//p' \
  | python3 -m json.tool --no-ensure-ascii --sort-keys --indent 2
```

Review the output before replacing
`rust/crates/aetower-mcp/src/tools/descriptors/tests/tools-list.json`.
Keep the result object containing `tools` without the JSON-RPC envelope.
Run `python3 scripts/generate-mcp-tools-doc.py --offline` to regenerate the
reference and FAQ from the fixture and cached examples, then rerun the checks.
