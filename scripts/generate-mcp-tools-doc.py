#!/usr/bin/env python3
"""Build or verify the public read-only MCP reference.

Use --offline for deterministic regeneration and --check in CI. With no
arguments, query the bundled CLI and refresh missing example outputs locally.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CLI = ROOT / "dist" / "Aetower.app" / "Contents" / "Helpers" / "aetower"
OUT = ROOT / "docs" / "mcp-tools.md"
FIXTURE = ROOT / "rust/crates/aetower-mcp/src/tools/descriptors/tests/tools-list.json"



# Curated operator questions per tool — the "what does this answer" line in
# the reference and the FAQPage structured data on the published page. Keep
# in the operator's voice; a derived fallback covers unmapped new tools.
TOOL_QUESTIONS = {
    "aetower_ai_runtime_report": "What are my AI agents doing right now, and which sessions need approval?",
    "aetower_capability_status": "Which permissions and adapters are working, and what should I fix next?",
    "aetower_current_snapshot": "What is running on this Mac right now, with friction scores?",
    "aetower_diagnostics_overview": "Is Aetower itself healthy?",
    "aetower_diagnostics_summary": "What diagnostic noise keeps repeating, grouped by subsystem and severity?",
    "aetower_diff_snapshots": "What changed on this machine between two points in time?",
    "aetower_entity_details": "What is everything Aetower knows about this one app or process group?",
    "aetower_entity_group_tree": "How do processes group into apps, sessions, and agent families?",
    "aetower_entity_process_tree": "Which processes belong to this entity, and which subtree carries the burden?",
    "aetower_explain_anomalies": "Why does this app look unusual right now?",
    "aetower_export_query": "How do I export a privacy-tiered slice of Aetower's data without writing files?",
    "aetower_history_data_quality": "Are there gaps or duplicates in the recorded history window?",
    "aetower_history_page": "How do I page through stored snapshots chronologically?",
    "aetower_history_store_health": "How big is the history database, and is it healthy?",
    "aetower_history_summary": "What does the recorded history cover, at a glance?",
    "aetower_host_alerts": "Is anything on this Mac alerting right now?",
    "aetower_host_pressure_report": "What is pressuring this Mac, and how much is Aetower contributing?",
    "aetower_host_summary": "How loaded is this Mac right now — CPU, memory, energy, thermal?",
    "aetower_investigation_bundle": "My Mac froze or crashed — what happened in that window?",
    "aetower_memory_breakdown": "Where is this process's memory actually going?",
    "aetower_process_action": "How do I suspend, resume, or quit a runaway process — with a preview first and verification after?",
    "aetower_process_action_history": "Which process actions ran recently, and what were their outcomes?",
    "aetower_process_inspect": "What is this PID — provenance, code signing, and context?",
    "aetower_process_open_resources": "Which files, sockets, and ports does this process hold open?",
    "aetower_process_sample": "What is this process doing right now, at stack level?",
    "aetower_profile_entity": "Which threads and queues are hot in this app?",
    "aetower_query_diagnostics": "How do I search Aetower's diagnostics with filters?",
    "aetower_reboot_report": "Why did this Mac reboot, and what did it look like just before?",
    "aetower_recent_changes": "What changed recently — which processes appeared, spiked, or crashed?",
    "aetower_recommendations": "What should I do about the current pressure on this machine?",
    "aetower_repository_inventory": "Which Git repositories exist on this machine, and what state are they in?",
    "aetower_repository_scorecard": "How does this GitHub repository score on supply-chain readiness?",
    "aetower_resource_cost_rollups": "What did this repo, session, or machine cost in estimated energy, dollars, and carbon?",
    "aetower_runtime_burst_explanation": "Why did the machine just spike?",
    "aetower_runtime_lag": "Is Aetower's engine keeping up with its tick cadence?",
    "aetower_session_health": "Is the whole Aetower session healthy end to end?",
    "aetower_storage_growth_insights": "What is growing on my disk, and how fast?",
    "aetower_storage_hygiene": "How do I scan developer storage for reclaimable artifacts?",
    "aetower_storage_hygiene_actions": "What cleanup actions are available, with guardrails, without rescanning?",
    "aetower_storage_hygiene_deep_scan": "How do I run a deeper storage scan than the default?",
    "aetower_storage_hygiene_items_page": "How do I page through the ranked storage items?",
    "aetower_storage_hygiene_overview": "How much disk space can I reclaim right now, and where?",
    "aetower_storage_hygiene_repo_detail": "What is taking up space inside this one repository?",
    "aetower_storage_pipeline_debug": "Is the cache-first storage pipeline healthy?",
    "aetower_storage_situation": "What is the fastest honest view of storage right now?",
    "aetower_support_bundle_manifest": "What would a support bundle include, before I export anything?",
    "aetower_top_findings": "What is straining my Mac right now?",
    "aetower_wakeup_attribution": "What is causing all these CPU wakeups?",
    "aetower_watch_self": "How much is Aetower itself costing the machine?",
}


def tool_question(name: str) -> str:
    fallback = "What does " + name + " return?"
    question = TOOL_QUESTIONS.get(name)
    if question is None:
        print(f"warning: no curated question for {name}; using fallback", file=sys.stderr)
        return fallback
    return question


def schema_rows(schema: dict, *, forensic_read: bool = False) -> list[str]:
    properties = schema.get("properties") or {}
    required = set(schema.get("required") or [])
    rows = []
    for name in sorted(properties):
        spec = properties[name]
        kind = spec.get("type", "any")
        if kind == "array" and "items" in spec:
            item = spec["items"]
            if not isinstance(item, dict) or not isinstance(item.get("type"), str):
                raise ValueError(f"{name} must describe its array items")
            kind = f"array of {item['type']}s"
        if "enum" in spec:
            kind = " · ".join(f"`{v}`" for v in spec["enum"])
        notes = []
        if name in required:
            notes.append("required")
        for key in ("minimum", "maximum", "default"):
            if key in spec:
                value = spec[key]
                if isinstance(value, bool):
                    value = json.dumps(value)
                notes.append(f"{key} {value}")
        if "maxItems" in spec:
            notes.append(f"maximum {spec['maxItems']} items")
        # These projections can synchronously walk in forensic mode despite
        # the shared mode field's more general cache-first description.
        if forensic_read and name == "mode":
            notes.append("Cache-first by default. Explicit forensic_verified can scan synchronously.")
        elif spec.get("description"):
            notes.append(str(spec["description"]))
        rows.append(f"| `{name}` | {kind} | {' · '.join(notes) or '—'} |")
    return rows



# The single approval-gated operator tool; absent from `aetower tools` when
# operator actions are hidden in Settings on the generating machine.
OPERATOR_TOOL = "aetower_process_action"

# Tools whose example call would be heavy or destructive to run casually.
EXAMPLE_SKIP = {
    OPERATOR_TOOL,
    "aetower_storage_hygiene_deep_scan",
    "aetower_storage_hygiene",
}

# Optional args that keep example outputs small.
OPTIONAL_EXAMPLE_ARGS = {
    "aetower_current_snapshot": {"entity_limit": 2},
    "aetower_query_diagnostics": {"limit": 3},
    "aetower_recent_changes": {"limit": 3},
}

HOME = str(pathlib.Path.home())
USERNAME = pathlib.Path.home().name
EXAMPLES_CACHE = ROOT / "docs" / "mcp-tools.examples.json"

# Absolute path prefixes that can appear in tool args or output but are not
# under $HOME, so the plain HOME substitution below cannot reach them. Each
# entry is (regex, replacement). Order matters: longer/more specific first.
PATH_SCRUBBERS = [
    # Any remaining /Users/<name>/... (a colleague's home, a second account).
    (re.compile(r"/Users/[^/\s\"']+"), "~"),
    # Other well-known absolute roots that identify a machine.
    (re.compile(r"/private/var/folders/[^\s\"']+"), "/private/var/folders/<redacted>"),
    (re.compile(r"/var/folders/[^\s\"']+"), "/var/folders/<redacted>"),
    (re.compile(r"/Volumes/[^\s\"']+"), "/Volumes/<redacted>"),
]

# Hardware/OS identifiers. These are not personal data on their own, but a
# published example carrying a real boot UUID or Bluetooth MAC links every
# snapshot in the doc to one specific machine, which defeats the point of a
# local-first privacy product.
IDENTIFIER_SCRUBBERS = [
    (re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
                r"[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"), "<boot-uuid>"),
    (re.compile(r"\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b"), "<mac-address>"),
]


def scrub(value):
    """Remove machine-identifying strings from a value about to be published.

    Applied to BOTH tool arguments and tool output. Args were previously only
    HOME-substituted, which left paths like
    /Users/<name>/.claude/plugins/... verbatim in the published docs.
    """
    if isinstance(value, str):
        text = value.replace(HOME, "~").replace(USERNAME, "operator")
        for pattern, replacement in PATH_SCRUBBERS:
            text = pattern.sub(replacement, text)
        for pattern, replacement in IDENTIFIER_SCRUBBERS:
            text = pattern.sub(replacement, text)
        return text
    if isinstance(value, dict):
        return {k: scrub(v) for k, v in value.items()}
    if isinstance(value, list):
        return [scrub(v) for v in value]
    return value


def decode_json(text: str) -> dict | list:
    payload = json.loads(text)
    if not isinstance(payload, (dict, list)):
        raise ValueError("MCP JSON must be an object or array")
    return payload


def records(value: object, field: str) -> list[dict]:
    if not isinstance(value, list) or not all(isinstance(row, dict) for row in value):
        raise ValueError(f"{field} must be an array of objects")
    return value


def parse_tools(text: str) -> list[dict]:
    payload = decode_json(text)
    tools = records(payload.get("tools") if isinstance(payload, dict) else payload, "tools")
    seen = set()
    for tool in tools:
        name = tool.get("name")
        if not isinstance(name, str) or not name.strip() or name in seen:
            raise ValueError("Tool names must be nonempty and unique")
        seen.add(name)
        if not isinstance(tool.get("description", ""), str):
            raise ValueError("Tool description must be text")
        schema = tool.get("inputSchema", {})
        if not isinstance(schema, dict):
            raise ValueError("Tool inputSchema must be an object")
        required = schema.get("required", [])
        if not isinstance(required, list) or not all(isinstance(k, str) for k in required):
            raise ValueError("Tool required fields must be an array of names")
        properties = schema.get("properties", {})
        if not isinstance(properties, dict) or not all(k in properties for k in required):
            raise ValueError("Tool properties must describe every required field")
        for spec in properties.values():
            if not isinstance(spec, dict) or not isinstance(spec.get("enum", []), list):
                raise ValueError("Invalid tool property schema")
    return tools


def parse_cache(text: str) -> dict:
    cache = decode_json(text)
    if not isinstance(cache, dict):
        raise ValueError("Example cache must be an object")
    for entry in cache.values():
        if (not isinstance(entry, dict) or not isinstance(entry.get("args"), dict)
                or not isinstance(entry.get("output"), (dict, list))):
            raise ValueError("Invalid cached tool example")
    return cache


def load_examples_cache() -> dict:
    if EXAMPLES_CACHE.exists():
        return parse_cache(EXAMPLES_CACHE.read_text())
    return {}


def save_examples_cache(cache: dict) -> None:
    EXAMPLES_CACHE.write_text(json.dumps(cache, indent=1, ensure_ascii=False) + "\n")


def call_tool(name: str, args: dict, attempts: int = 3) -> dict | list | None:
    cmd = [str(CLI), "call", name, "--json"]
    for key, value in args.items():
        cmd += ["--arg", f"{key}={json.dumps(value)}"]
    for attempt in range(attempts):
        if attempt:
            __import__("time").sleep(8)  # let a busy engine catch its breath
        try:
            raw = subprocess.run(cmd, capture_output=True, text=True, timeout=90)
        except subprocess.TimeoutExpired:
            continue
        if raw.returncode != 0:
            continue
        try:
            return decode_json(raw.stdout)
        except ValueError:
            continue
    return None


def seed_values() -> dict:
    seeds = {}
    now = int(__import__("time").time() * 1000)
    seeds["end_millis"] = now
    seeds["start_millis"] = now - 30 * 60 * 1000
    seeds["after_millis"] = now
    seeds["before_millis"] = now - 30 * 60 * 1000
    payload = call_tool("aetower_current_snapshot", {"entity_limit": 3})
    if payload is None:
        payload = {}
    if not isinstance(payload, dict) or not isinstance(payload.get("snapshot", payload), dict):
        raise ValueError("Expected an object for the current snapshot")
    snapshot = payload.get("snapshot", payload)
    entities = records(snapshot.get("entities", []), "entities")
    if entities:
        seeds["entity_id"] = entities[0].get("entity_id") or entities[0].get("id")
        if seeds["entity_id"] is not None and not isinstance(seeds["entity_id"], str):
            raise ValueError("Expected a text entity ID")
        for entity in entities:
            for component in records(entity.get("components", []), "components"):
                pid = component.get("process_id") or component.get("pid")
                if pid:
                    if type(pid) is not int or pid <= 0:
                        raise ValueError("Expected a positive integer PID")
                    seeds["pid"] = pid
                    break
            if "pid" in seeds:
                break
    inventory = call_tool("aetower_repository_inventory", {})
    if inventory is None:
        inventory = {}
    if not isinstance(inventory, dict):
        raise ValueError("Expected a repository inventory object")
    repos = inventory.get("repository_inventory", inventory.get("repositories", []))
    for repo in records(repos, "repositories"):
        root = repo.get("root") or repo.get("path") or repo.get("repo_root")
        if root:
            if not isinstance(root, str):
                raise ValueError("Expected a text repository root")
            seeds["repo_root"] = root
            break
    missing = {"entity_id", "pid"} - set(seeds)
    if missing:
        print(f"warning: seeds missing after snapshot: {sorted(missing)}", file=sys.stderr)
    return {k: v for k, v in seeds.items() if v is not None}


def sanitize(value, depth: int = 0):
    if depth >= 5 and isinstance(value, (dict, list)):
        return "…"
    if isinstance(value, dict):
        items = list(value.items())
        trimmed = {k: sanitize(v, depth + 1) for k, v in items[:12]}
        if len(items) > 12:
            trimmed["…"] = f"{len(items) - 12} more fields"
        return trimmed
    if isinstance(value, list):
        if len(value) > 2:
            return [sanitize(value[0], depth + 1), f"… {len(value) - 1} more items"]
        return [sanitize(v, depth + 1) for v in value]
    if isinstance(value, str):
        text = scrub(value)
        return text[:96] + "…" if len(text) > 96 else text
    return value


def example_block(name: str, schema: dict, seeds: dict, cache: dict) -> list[str]:
    if name in EXAMPLE_SKIP:
        return []
    cached = cache.get(name)
    if cached is None:
        required = schema.get("required") or []
        args = {}
        for key in required:
            if key not in seeds:
                print(f"warning: no seed for {name}.{key}; skipping example", file=sys.stderr)
                return []
            args[key] = seeds[key]
        args.update(OPTIONAL_EXAMPLE_ARGS.get(name, {}))
        payload = call_tool(name, args, attempts=1)
        if payload is None:
            print(f"warning: example call failed for {name} (will retry next run)", file=sys.stderr)
            return []
        # Cache the SANITIZED payload: times/paths are already normalized and
        # nothing personal is persisted. Time-window args are cached as a
        # readable placeholder so the invocation line stays meaningful.
        # Args go through scrub() too: the invocation line is rendered into
        # the published doc, so an unsanitized repo_root would publish the
        # generating machine's absolute home path.
        display_args = {
            k: ("<epoch-millis>" if k.endswith("_millis") else scrub(v))
            for k, v in args.items()
        }
        cached = {"args": display_args, "output": sanitize(payload)}
        cache[name] = cached
        save_examples_cache(cache)
    rendered = json.dumps(cached["output"], indent=1, ensure_ascii=False)
    lines = rendered.splitlines()
    if len(lines) > 40:
        lines = lines[:40] + ["…"]
    shown_args = " ".join(
        f"--arg {k}={v if v == '<epoch-millis>' else json.dumps(v)}"
        for k, v in cached["args"].items()
    )
    invocation = f"aetower call {name}" + (f" {shown_args}" if shown_args else "")
    return [
        "",
        f"Example — `{invocation}`:",
        "",
        "```json",
        *lines,
        "```",
    ]

def live_tools() -> list[dict]:
    if not CLI.exists():
        print(f"error: CLI not found at {CLI}", file=sys.stderr)
        raise SystemExit(1)
    raw = subprocess.run(
        [str(CLI), "tools", "--json"], capture_output=True, text=True, timeout=30
    )
    if raw.returncode != 0:
        print(f"error: aetower tools failed: {raw.stderr.strip()}", file=sys.stderr)
        raise SystemExit(1)
    return parse_tools(raw.stdout)


def reference_pages(tools: list[dict], live: bool) -> dict[pathlib.Path, str]:
    # The guarded action is documented separately regardless of local Settings.
    tools = sorted((t for t in tools if t["name"] != OPERATOR_TOOL), key=lambda t: t["name"])
    cache = load_examples_cache()
    missing = [t["name"] for t in tools if t["name"] not in cache and t["name"] not in EXAMPLE_SKIP]
    seeds = {}
    if live and missing:
        print(f"collecting example seeds… ({len(missing)} examples missing)", file=sys.stderr)
        seeds = seed_values()

    total = len(tools) + 1
    lines = [
        "# MCP tool reference",
        "",
        "> Generated from MCP tool descriptors by `scripts/generate-mcp-tools-doc.py`. Do not edit by hand.",
        "",
        f"Aetower's local MCP server exposes **{total} tools** — "
        f"{total - 1} read-only tools plus one guarded operator action. "
        "Operator actions are visible to trusted local clients by "
        "default, every action stays preview- and approval-gated, and Settings "
        "can hide operator actions to force a read-only surface. "
        f"This reference documents the {len(tools)} read-only tools. The "
        f"operator action `{OPERATOR_TOOL}` is covered in [Local MCP](local-mcp.md).",
        "",
        "Call any tool from the shell with "
        "`aetower call <name> [--json]`, or from any MCP client over the "
        "bundled `aetower-mcp` helper.",
        "",
    ]
    faq_entries = []
    for tool in tools:
        question = tool_question(tool["name"])
        description = tool.get("description", "").strip()
        faq_entries.append(
            {
                "q": question,
                "a": (
                    f"Use the `{tool['name']}` MCP tool "
                    f"(or `aetower call {tool['name']}` from the shell). {description}"
                ),
            }
        )
        lines.append(f"## `{tool['name']}`")
        lines.append("")
        lines.append(f"*{question}*")
        lines.append("")
        lines.append(description)
        if tool["name"] == "aetower_storage_hygiene_deep_scan":
            lines.extend(["", "The table shows advertised schema defaults. If omitted from the request, "
                          "the server uses depth 5 and limit 80. Pass both explicitly for predictable results."])
        forensic_read = tool["name"] in {
            "aetower_storage_hygiene_overview", "aetower_storage_hygiene_actions",
            "aetower_storage_hygiene_items_page", "aetower_storage_hygiene_repo_detail",
        }
        if forensic_read:
            lines.extend(["", "For background verification, omit `mode` and set `refresh=true` and "
                          "`refresh_mode=forensic_verified`. See [Local MCP](local-mcp.md)."])
        if tool["name"] == "aetower_storage_hygiene_overview":
            lines.extend(["", "The read uses a fixed limit of 40. The `limit` parameter applies to refresh."])
        rows = schema_rows(tool.get("inputSchema") or {}, forensic_read=forensic_read)
        if rows:
            lines.append("")
            lines.append("| Parameter | Type | Notes |")
            lines.append("|---|---|---|")
            lines.extend(rows)
        if live or tool["name"] in cache:
            lines.extend(example_block(tool["name"], tool.get("inputSchema") or {}, seeds, cache))
        lines.append("")

    return {
        OUT: "\n".join(lines).rstrip() + "\n",
        OUT.with_suffix(".faq.json"): json.dumps(faq_entries, indent=1, ensure_ascii=False) + "\n",
    }


def offline_pages() -> dict[pathlib.Path, str]:
    tools = parse_tools(FIXTURE.read_text())
    if not any(t["name"] == OPERATOR_TOOL for t in tools):
        raise ValueError("the checked registry must include the guarded action")
    return reference_pages(tools, live=False)


def stale_pages(pages: dict[pathlib.Path, str]) -> list[pathlib.Path]:
    return [path for path, body in pages.items() if not path.is_file() or path.read_text() != body]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--offline", action="store_true", help="use locked descriptors and cached examples only")
    mode.add_argument("--check", action="store_true", help="verify both committed pages offline")
    args = parser.parse_args()
    pages = offline_pages() if args.offline or args.check else reference_pages(live_tools(), live=True)
    if args.check:
        errors = stale_pages(pages)
        if errors:
            raise SystemExit("Stale MCP reference " + ", ".join(path.name for path in errors)
                             + ". Run python3 scripts/generate-mcp-tools-doc.py --offline")
        return
    for path, body in pages.items():
        path.write_text(body)
        print(f"wrote {path.name}")


if __name__ == "__main__":
    main()
