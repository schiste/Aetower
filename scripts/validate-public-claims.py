#!/usr/bin/env python3
"""Validate release-facing Aetower claims against source and artifacts.

This script is intentionally conservative: public website claims should be
backed by code defaults, generated release metadata, or reachable published
assets. It can run in two modes:

  * local/source mode (default): validates source defaults and any local dist/
    artifacts that are present.
  * published mode (--published): additionally validates the public appcast and
    release asset URLs before the website deploys.
"""

from __future__ import annotations

import argparse
import ast
import os
import plistlib
import re
import runpy
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
release_url = runpy.run_path(str(ROOT / "scripts/check-release-config.py"))["release_url"]
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
EXPECTED_HISTORY_RETENTION_DAYS = 7
EXPECTED_PLATFORM = "arm64"


@dataclass
class CheckResult:
    name: str
    detail: str
    status: str = "PASS"


class ClaimsValidator:
    def __init__(self) -> None:
        self.results: list[CheckResult] = []
        self.failures: list[CheckResult] = []

    def pass_(self, name: str, detail: str) -> None:
        self.results.append(CheckResult(name=name, detail=detail))

    def skip(self, name: str, detail: str) -> None:
        self.results.append(CheckResult(name=name, detail=detail, status="SKIP"))

    def fail(self, name: str, detail: str) -> None:
        result = CheckResult(name=name, detail=detail, status="FAIL")
        self.results.append(result)
        self.failures.append(result)

    def require(self, condition: bool, name: str, detail: str) -> bool:
        if condition:
            self.pass_(name, detail)
            return True
        self.fail(name, detail)
        return False

    def print_summary(self) -> None:
        for result in self.results:
            print(f"{result.status:4} {result.name}: {result.detail}")
        if self.failures:
            print("\nclaims validation failed:", file=sys.stderr)
            for failure in self.failures:
                print(f"  - {failure.name}: {failure.detail}", file=sys.stderr)


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def missing_needles(source: str, needles: list[str]) -> list[str]:
    return [needle for needle in needles if needle not in source]


def load_release_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip().strip("'\"")
        if key and key not in os.environ:
            values[key] = value
    return values


def env_value(env: dict[str, str], key: str, default: str = "") -> str:
    return os.environ.get(key) or env.get(key) or default


def parse_rust_constants(source: str) -> dict[str, str]:
    return dict(
        re.findall(
            r"^const\s+([A-Z0-9_]+)\s*:\s*[^=]+=\s*([^;]+);",
            source,
            flags=re.MULTILINE,
        )
    )


def evaluate_const(name: str, expressions: dict[str, str], memo: dict[str, int]) -> int:
    if name in memo:
        return memo[name]
    if name not in expressions:
        raise KeyError(name)
    value = evaluate_expr(expressions[name], expressions, memo)
    memo[name] = value
    return value


def evaluate_expr(expr: str, expressions: dict[str, str], memo: dict[str, int]) -> int:
    tree = ast.parse(expr, mode="eval")

    def visit(node: ast.AST) -> int:
        if isinstance(node, ast.Expression):
            return visit(node.body)
        if isinstance(node, ast.Constant) and isinstance(node.value, int):
            return node.value
        if isinstance(node, ast.Name):
            return evaluate_const(node.id, expressions, memo)
        if isinstance(node, ast.BinOp):
            left = visit(node.left)
            right = visit(node.right)
            if isinstance(node.op, ast.Add):
                return left + right
            if isinstance(node.op, ast.Sub):
                return left - right
            if isinstance(node.op, ast.Mult):
                return left * right
            if isinstance(node.op, ast.Div):
                return left // right
            if isinstance(node.op, ast.FloorDiv):
                return left // right
        raise ValueError(f"unsupported const expression: {expr}")

    return visit(tree)


def check_history_retention(validator: ClaimsValidator) -> None:
    source = read_text(ROOT / "rust/crates/aetower-core/src/engine.rs")
    constants = parse_rust_constants(source)
    memo: dict[str, int] = {}
    expected_millis = EXPECTED_HISTORY_RETENTION_DAYS * 86_400_000
    try:
        regression = evaluate_const("REGRESSION_WINDOW_MILLIS", constants, memo)
        retention = evaluate_const("DEFAULT_HISTORY_RETENTION_MILLIS", constants, memo)
        emergency = evaluate_const("EMERGENCY_HISTORY_RETENTION_MILLIS", constants, memo)
        soft_cap = evaluate_const("HISTORY_SOFT_MAX_BYTES", constants, memo)
        hard_cap = evaluate_const("HISTORY_HARD_MAX_BYTES", constants, memo)
        wal_cap = evaluate_const("HISTORY_MAX_WAL_BYTES", constants, memo)
    except Exception as error:  # noqa: BLE001 - report exact validation failure.
        validator.fail("history retention days", f"could not evaluate retention constants: {error}")
        return

    validator.require(
        retention == expected_millis and regression == expected_millis,
        "history retention days",
        f"default={retention // 86_400_000}d regression={regression // 86_400_000}d",
    )
    validator.require(
        0 < emergency < retention and 0 < soft_cap < hard_cap and wal_cap > 0,
        "history storage caps",
        f"emergency={emergency} soft={soft_cap} hard={hard_cap} wal={wal_cap}",
    )


def descriptor_block(source: str, tool_name: str) -> str:
    marker = f'"{tool_name}"'
    start = source.find(marker)
    if start < 0:
        return ""
    descriptor_start = source.rfind("ToolDescriptor::", 0, start)
    next_start = source.find("ToolDescriptor::", start + len(marker))
    if next_start < 0:
        next_start = len(source)
    return source[descriptor_start:next_start]


def check_mcp_default_tool_safety(validator: ClaimsValidator) -> None:
    descriptors = read_text(ROOT / "rust/crates/aetower-mcp/src/tools/descriptors.rs")
    lib = read_text(ROOT / "rust/crates/aetower-mcp/src/lib.rs")
    settings = read_text(ROOT / "macos/Sources/AetowerUI/SettingsStore.swift")
    process_action = descriptor_block(descriptors, "aetower_process_action")

    validator.require(
        "tool_definitions_for_mode(true)" in descriptors
        and "TOOL_LIST_RESULT_OPERATOR" in descriptors
        and swift_default_true(settings, "localMcpOperatorActionsEnabled"),
        "MCP default operator visibility",
        "operator actions are visible by default and hideable via settings.localMcpOperatorActionsEnabled",
    )
    validator.require(
        bool(process_action) and ".operator_action()" in process_action,
        "MCP process action hideable",
        "aetower_process_action descriptor is operator-action gated for read-only mode",
    )
    validator.require(
        "default_operator_tools_list_includes_process_action" in lib
        and "hidden_operator_tools_list_excludes_process_action" in lib
        and 'name == "aetower_process_action"' in lib
        and "hidden_operator_tools_call_hides_process_action_even_by_name" in lib,
        "MCP safety tests present",
        "default visibility and hidden-mode direct-call blocking are pinned by Rust tests",
    )


def check_published_tool_count(validator: ClaimsValidator) -> None:
    """Every published '<N> tools' figure must match the registered descriptor count."""
    descriptors = read_text(ROOT / "rust/crates/aetower-mcp/src/tools/descriptors.rs")
    registered = len(set(re.findall(r'"(aetower_[a-z_]+)"', descriptors)))
    try:
        generator = runpy.run_path(str(ROOT / "scripts/generate-mcp-tools-doc.py"))
        stale = generator["stale_pages"](generator["offline_pages"]())
        validator.require(
            not stale,
            "MCP reference and FAQ",
            "checked against the locked tool registry" if not stale else
            "regenerate with --offline: " + ", ".join(path.name for path in stale),
        )
    except (OSError, ValueError, KeyError) as error:
        validator.fail("MCP reference and FAQ", str(error))
    published_sources = [
        ROOT / "docs/mcp-tools.md",
        ROOT / "site/llms.txt",
        ROOT / "scripts/build-site-pages.py",
        ROOT / "site/pages/comparisons.html",
    ]
    mismatches = []
    for path in published_sources:
        # Matches bare "<N> tools" claims; qualified counts like
        # "45 read-only tools" are intentionally out of scope.
        for count in re.findall(r"(\d+)\s+tools", read_text(path)):
            if int(count) != registered:
                mismatches.append(f"{path.name} says {count}")
    validator.require(
        registered > 0 and not mismatches,
        "published MCP tool count",
        f"descriptors register {registered} tools"
        + (f"; stale claims: {', '.join(mismatches)}" if mismatches else ""),
    )


def swift_default_false(source: str, property_name: str) -> bool:
    pattern = (
        rf"self\.{re.escape(property_name)}\s*=\s*defaults\.object"
        rf"\([^)]*{re.escape(property_name)}Key[^)]*\)\s*as\?\s*Bool\s*\?\?\s*false"
    )
    return re.search(pattern, source, flags=re.DOTALL) is not None


def swift_default_true(source: str, property_name: str) -> bool:
    pattern = (
        rf"self\.{re.escape(property_name)}\s*=\s*defaults\.object"
        rf"\([^)]*{re.escape(property_name)}Key[^)]*\)\s*as\?\s*Bool\s*\?\?\s*true"
    )
    return re.search(pattern, source, flags=re.DOTALL) is not None


def check_outbound_defaults(validator: ClaimsValidator) -> None:
    source = read_text(ROOT / "macos/Sources/AetowerUI/SettingsStore.swift")
    toggles = [
        "telemetryEnabled",
        "binaryReputationEnabled",
        "autoRegisterLocalMcpClientsEnabled",
        "fleetEnabled",
        "storageScheduledScansEnabled",
        "privilegedHelperEnabled",
    ]
    missing = [name for name in toggles if not swift_default_false(source, name)]
    validator.require(
        not missing,
        "default outbound toggles off",
        "off by default: " + ", ".join(toggles) if not missing else "missing false defaults: " + ", ".join(missing),
    )
    validator.require(
        "self.exportPrivacyTier = Self.persistedExportPrivacyTier(defaults: defaults)" in source
        and "guard let raw = stored as? String else { return .redacted }" in source
        and "return ExportPrivacyTier(rawValue: raw) ?? .redacted" in source
        and "includeSensitiveExportsKey) as? Bool ?? false" in source
        and "return legacySensitive ? .full : .redacted" in source
        and "githubOAuthClientIDKey) ?? \"\"" in source
        and "cloudflareOAuthClientIDKey) ?? \"\"" in source,
        "default outbound credentials empty",
        "privacy tier defaults redacted and provider client IDs default empty",
    )
    validator.require(
        swift_default_false(source, "fleetEnabled"),
        "Fleet default off",
        "settings.fleetEnabled defaults to false",
    )


def check_storage_materialized_workflow(validator: ClaimsValidator) -> None:
    state_store = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs")
    schema = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/state_store/schema.rs")
    projection = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/projection.rs")
    report = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/report.rs")
    jobs = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/jobs.rs")
    events = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/events.rs")
    incremental = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/incremental.rs")
    cleanup = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/cleanup.rs")
    models = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/models.rs")
    storage_tests = read_text(ROOT / "rust/crates/aetower-mcp/src/reports/storage/tests/mod.rs")
    tools_storage = read_text(ROOT / "rust/crates/aetower-mcp/src/tools/storage.rs")
    tool_descriptors = read_text(ROOT / "rust/crates/aetower-mcp/src/tools/descriptors.rs")
    app_state = read_text(ROOT / "macos/Sources/AetowerUI/AppState.swift")
    storage_view = read_text(ROOT / "macos/Sources/AetowerUI/StorageView.swift")
    situation_model = read_text(ROOT / "macos/Sources/AetowerUI/StorageSituationModel.swift")
    ffi = read_text(ROOT / "macos/Sources/AetowerBindings/aetower_ffi.swift")

    required_tables = [
        "storage_path",
        "storage_directory_rollup",
        "storage_domain",
        "storage_dirty_path",
        "storage_event_cursor",
        "storage_measurement_job",
        "storage_situation_snapshot",
    ]
    missing_tables = [
        table
        for table in required_tables
        if f"CREATE TABLE IF NOT EXISTS {table}" not in schema
    ]
    validator.require(
        not missing_tables,
        "storage materialized index schema",
        "tables present: " + ", ".join(required_tables)
        if not missing_tables
        else "missing tables: " + ", ".join(missing_tables),
    )

    first_paint_contract = {
        "Rust storage_situation_json export": "pub fn storage_situation_json" in projection,
        "snapshot overlay": "load_situation_snapshot" in projection
        and "overlay_storage_situation_snapshot" in projection,
        "snapshot persistence": "persist_storage_situation_snapshot_for_index" in projection,
        "MCP storage situation tool": '"aetower_storage_situation"' in tool_descriptors
        and "tool_storage_situation" in tools_storage,
        "Swift FFI bridge": "func storageSituationJson" in ffi,
        "Swift situation model": "struct StorageSituationModel" in situation_model,
        "AppState cached situation": "private(set) var storageSituation" in app_state
        and "loadStorageSituationForDisplay" in app_state,
        "Storage first paint": "storageSituationFirstPaint" in storage_view
        and "showKnownPaths: state.storageHygieneReport == nil" in storage_view,
    }
    missing_first_paint = [name for name, present in first_paint_contract.items() if not present]
    validator.require(
        not missing_first_paint,
        "storage cache-first app path",
        "StorageSituation reaches MCP, FFI, AppState, and first paint"
        if not missing_first_paint
        else "missing: " + ", ".join(missing_first_paint),
    )

    projection_missing = missing_needles(
        report + jobs,
        [
            "build_storage_hygiene_report_from_index",
            "Compatibility report projected from the materialized storage index/situation",
            "Cache-first projection does not run live git status or active file-handle checks",
            "StorageScanMode::InstantCached",
            "StorageScanMode::ForensicVerified",
            "build_storage_hygiene_verification_report_with_options",
        ],
    )
    validator.require(
        not projection_missing,
        "storage report projection contract",
        "instant reads project from index; forensic remains explicit verification"
        if not projection_missing
        else "missing symbols: " + ", ".join(projection_missing),
    )

    event_missing = missing_needles(
        events + state_store,
        [
            "poll_native_storage_filesystem_events",
            "storage_event_flags_indicate_unknown_gap",
            "record_native_filesystem_events",
            "storage_event_cursor",
            "mark_unknown_gap_roots",
            "dirty_path_summary",
        ],
    )
    validator.require(
        not event_missing,
        "storage event replay and gap tracking",
        "native/ledger events persist cursor, dirty paths, and unknown gaps"
        if not event_missing
        else "missing symbols: " + ", ".join(event_missing),
    )

    incremental_missing = missing_needles(
        incremental + state_store,
        [
            "measure_dirty_storage_subtrees_once",
            "load_dirty_path_records",
            "store_indexed_row",
            "remove_indexed_subtree",
            "commit_typed_storage_domains",
            "persist_storage_situation_snapshot_for_index",
        ],
    )
    validator.require(
        not incremental_missing,
        "storage incremental measurement",
        "dirty subtrees update indexed rows, typed domains, and snapshots"
        if not incremental_missing
        else "missing symbols: " + ", ".join(incremental_missing),
    )

    safety_missing = missing_needles(
        models + cleanup,
        [
            "facts_stale",
            "facts_partial",
            "unknown_gap_above_path",
            "Storage facts are stale",
            "Storage facts are partial",
            "unknown gap above this path",
            "cleanup_allowed",
        ],
    )
    validator.require(
        not safety_missing,
        "storage cleanup fresh-facts gate",
        "stale, partial, and unknown-gap rows stay visible but cannot be one-click cleaned"
        if not safety_missing
        else "missing symbols: " + ", ".join(safety_missing),
    )

    required_tests = [
        "storage_situation_snapshot_preserves_partial_empty_cache_status",
        "storage_hygiene_mode_json_projects_from_index_unless_forensic",
        "storage_dirty_queue_records_and_clears_subtree_events",
        "storage_dirty_queue_marks_unknown_gap_for_dropped_events",
        "storage_size_index_fingerprint_rejects_changed_file_metadata",
        "storage_size_index_directory_fingerprint_rejects_shallow_child_changes",
        "storage_dirty_queue_coalesces_to_nearest_indexed_ancestor",
        "storage_incremental_measurer_updates_dirty_subtree_and_snapshot",
        "cleanup_guardrails_gate_cleanup_on_fresh_storage_facts",
    ]
    missing_tests = missing_needles(storage_tests, [f"fn {test_name}" for test_name in required_tests])
    validator.require(
        not missing_tests,
        "storage materialized workflow tests",
        "focused Rust tests cover cache-first, event replay/loss, fingerprints, coalescing, incremental refresh, and cleanup gating"
        if not missing_tests
        else "missing tests: " + ", ".join(test.replace("fn ", "") for test in missing_tests),
    )


@dataclass
class ReleaseContext:
    dist_dir: Path
    app_dir: Path
    appcast_path: Path
    appcast_dir: Path
    source_dir: Path
    public_base_url: str
    appcast_url: str
    expected_version: str | None
    expected_build: str | None
    expected_min_system: str | None


def plist_value(metadata: dict[str, object], key: str) -> str | None:
    value = metadata.get(key)
    if value is not None and (not isinstance(value, str) or not value.strip()):
        raise ValueError(f"{key} must be a nonempty string")
    return value


def app_metadata(app_dir: Path) -> dict[str, str | None]:
    plist_path = app_dir / "Contents/Info.plist"
    with plist_path.open("rb") as handle:
        plist = plistlib.load(handle)
    if not isinstance(plist, dict):
        raise ValueError("Info.plist must be a dictionary")
    feed = plist_value(plist, "SUFeedURL")
    return {
        "version": plist_value(plist, "CFBundleShortVersionString"),
        "build": plist_value(plist, "CFBundleVersion"),
        "feed_url": release_url(feed) if feed else None,
        "min_system": plist_value(plist, "LSMinimumSystemVersion"),
    }


def release_context(env: dict[str, str]) -> ReleaseContext:
    dist_dir = Path(env_value(env, "AETOWER_DIST_DIR", str(ROOT / "dist")))
    app_dir = Path(env_value(env, "AETOWER_APP_DIR", str(dist_dir / "Aetower.app")))
    appcast_dir = Path(env_value(env, "AETOWER_APPCAST_DIR", str(dist_dir / "appcast")))
    appcast_path = Path(env_value(env, "AETOWER_APPCAST_PATH", str(appcast_dir / "appcast.xml")))
    source_dir = Path(env_value(env, "AETOWER_SOURCE_ARCHIVE_DIR", str(dist_dir / "source")))

    metadata: dict[str, str | None] = {}
    if (app_dir / "Contents/Info.plist").is_file():
        metadata = app_metadata(app_dir)

    expected_version = env_value(env, "AETOWER_VERSION") or metadata.get("version")
    expected_build = env_value(env, "AETOWER_BUILD_NUMBER") or metadata.get("build")
    expected_min_system = metadata.get("min_system")
    appcast_url = env_value(env, "AETOWER_APPCAST_URL") or metadata.get("feed_url") or ""
    public_base_url = env_value(env, "AETOWER_PUBLIC_BASE_URL")
    if not public_base_url and appcast_url.endswith("/releases/appcast.xml"):
        public_base_url = appcast_url[: -len("/releases/appcast.xml")]
    if not public_base_url:
        public_base_url = "https://aetower.dev"
    if not appcast_url:
        appcast_url = public_base_url.rstrip("/") + "/releases/appcast.xml"

    return ReleaseContext(
        dist_dir=dist_dir,
        app_dir=app_dir,
        appcast_path=appcast_path,
        appcast_dir=appcast_dir,
        source_dir=source_dir,
        public_base_url=release_url(public_base_url.rstrip("/")),
        appcast_url=release_url(appcast_url),
        expected_version=expected_version,
        expected_build=expected_build,
        expected_min_system=expected_min_system,
    )


@dataclass(frozen=True)
class AppcastMetadata:
    version: str
    build: str
    min_system: str
    hardware: str
    enclosure_url: str
    enclosure_length: int
    ed_signature: str


def parse_appcast(data: bytes, feed_url: str | None = None) -> AppcastMetadata:
    root = ET.fromstring(data)
    ns = {"sparkle": SPARKLE_NS}
    item = root.find("./channel/item")
    if item is None:
        raise ValueError("missing channel/item")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ValueError("missing enclosure")

    def text(tag: str) -> str:
        value = item.findtext(tag, namespaces=ns)
        return (value or "").strip()

    length_raw = enclosure.attrib.get("length", "").strip()
    if not re.fullmatch(r"0*[1-9][0-9]*", length_raw):
        raise ValueError("Enclosure length must be a positive byte count")
    return AppcastMetadata(
        version=text("sparkle:shortVersionString"),
        build=text("sparkle:version"),
        min_system=text("sparkle:minimumSystemVersion"),
        hardware=text("sparkle:hardwareRequirements"),
        enclosure_url=release_url(enclosure.attrib.get("url", "").strip(), relative_to=feed_url),
        enclosure_length=int(length_raw),
        ed_signature=enclosure.attrib.get(f"{{{SPARKLE_NS}}}edSignature", "").strip(),
    )


def validate_appcast_metadata(
    validator: ClaimsValidator,
    appcast: AppcastMetadata,
    context: ReleaseContext,
    label: str,
) -> None:
    exact_version_ok = not context.expected_version or appcast.version == context.expected_version
    exact_build_ok = not context.expected_build or appcast.build == context.expected_build
    min_system_ok = not context.expected_min_system or appcast.min_system == context.expected_min_system
    validator.require(
        bool(appcast.version)
        and bool(appcast.build)
        and exact_version_ok
        and exact_build_ok
        and appcast.hardware == EXPECTED_PLATFORM
        and min_system_ok,
        f"{label} appcast version/build/platform",
        (
            f"version={appcast.version} build={appcast.build} "
            f"hardware={appcast.hardware} min_system={appcast.min_system}"
        ),
    )
    validator.require(
        bool(appcast.ed_signature),
        f"{label} appcast signed archive",
        f"archive={appcast.enclosure_url} signature={'present' if appcast.ed_signature else 'missing'}",
    )


def check_cli_bundled(validator: ClaimsValidator, context: ReleaseContext) -> None:
    package_script = read_text(ROOT / "scripts/package-macos.sh")
    source_contract_ok = (
        'cp "$ROOT/rust/target/release/aetower" "$HELPER_DIR/aetower"' in package_script
        and 'sign_target "$HELPER_DIR/aetower" runtime' in package_script
    )
    if context.app_dir.is_dir():
        cli = context.app_dir / "Contents/Helpers/aetower"
        validator.require(
            cli.is_file() and os.access(cli, os.X_OK),
            "CLI binary bundled",
            str(cli),
        )
    else:
        validator.skip("CLI binary bundled", f"local app bundle absent: {context.app_dir}")
    validator.require(
        source_contract_ok,
        "CLI packaging contract",
        "package-macos.sh copies and signs Contents/Helpers/aetower",
    )


def check_local_release_artifacts(
    validator: ClaimsValidator,
    context: ReleaseContext,
    require_local_release: bool,
) -> None:
    local_artifacts_present = context.app_dir.is_dir() or context.appcast_path.is_file()
    if not local_artifacts_present and not require_local_release:
        validator.skip("local release artifacts", "dist/Aetower.app and dist/appcast/appcast.xml are absent")
        check_cli_bundled(validator, context)
        return

    if not validator.require(context.app_dir.is_dir(), "local app bundle", str(context.app_dir)):
        return
    info_plist = context.app_dir / "Contents/Info.plist"
    if not validator.require(info_plist.is_file(), "local app metadata", str(info_plist)):
        return
    metadata = app_metadata(context.app_dir)
    validator.require(
        bool(metadata["version"]) and bool(metadata["build"]) and bool(metadata["feed_url"]),
        "local app release metadata",
        f"version={metadata['version']} build={metadata['build']} feed={metadata['feed_url']}",
    )

    check_cli_bundled(validator, context)

    if not validator.require(context.appcast_path.is_file(), "local appcast exists", str(context.appcast_path)):
        return
    try:
        appcast = parse_appcast(context.appcast_path.read_bytes(), context.appcast_url)
    except Exception as error:  # noqa: BLE001 - report exact validation failure.
        validator.fail("local appcast parse", str(error))
        return
    validate_appcast_metadata(validator, appcast, context, "local")

    archive_path = context.appcast_dir / Path(urlsplit(appcast.enclosure_url).path).name
    length_ok = archive_path.is_file() and archive_path.stat().st_size == appcast.enclosure_length
    validator.require(
        length_ok,
        "local appcast archive exists",
        f"{archive_path} length={appcast.enclosure_length}",
    )

    if context.expected_version and context.expected_build:
        versioned_source = context.source_dir / f"Aetower-{context.expected_version}-{context.expected_build}-source.tar.gz"
        latest_source = context.source_dir / "Aetower-source.tar.gz"
        validator.require(
            versioned_source.is_file() and latest_source.is_file(),
            "source archive exists",
            f"{versioned_source.name} and {latest_source.name}",
        )
        validator.require(
            (Path(str(versioned_source) + ".sha256")).is_file()
            and (Path(str(latest_source) + ".sha256")).is_file(),
            "source archive checksums exist",
            "versioned and latest .sha256 files",
        )
    else:
        validator.fail("source archive exists", "expected version/build unavailable")


def fetch_url(url: str, timeout: float) -> bytes:
    request = urllib.request.Request(url, method="GET", headers={"User-Agent": "aetower-claims-validator/1"})
    with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310 - release gate fetches configured URLs.
        return response.read()


def check_url_reachable(validator: ClaimsValidator, name: str, url: str, timeout: float) -> bool:
    try:
        request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "aetower-claims-validator/1"})
        with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310
            status = response.status
        return validator.require(200 <= status < 400, name, f"{status} {url}")
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError):
        try:
            request = urllib.request.Request(
                url,
                method="GET",
                headers={"User-Agent": "aetower-claims-validator/1", "Range": "bytes=0-0"},
            )
            with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310
                status = response.status
            return validator.require(200 <= status < 400, name, f"{status} {url}")
        except Exception as error:  # noqa: BLE001 - report exact validation failure.
            validator.fail(name, f"unreachable: {url} ({error})")
            return False


def check_published_release_assets(
    validator: ClaimsValidator,
    context: ReleaseContext,
    timeout: float,
) -> None:
    try:
        appcast_data = fetch_url(context.appcast_url, timeout)
        appcast = parse_appcast(appcast_data, context.appcast_url)
    except Exception as error:  # noqa: BLE001 - report exact validation failure.
        validator.fail("published appcast reachable", f"{context.appcast_url} ({error})")
        return

    validator.pass_("published appcast reachable", context.appcast_url)
    validate_appcast_metadata(validator, appcast, context, "published")

    version = context.expected_version or appcast.version
    build = context.expected_build or appcast.build
    base = context.public_base_url
    urls = [
        ("published immutable Sparkle archive", appcast.enclosure_url),
        ("published latest ZIP", f"{base}/releases/Aetower.zip"),
        ("published latest DMG", f"{base}/releases/Aetower.dmg"),
        ("published latest PKG", f"{base}/releases/Aetower.pkg"),
        ("published Homebrew cask", f"{base}/homebrew/Casks/aetower.rb"),
        ("published third-party notices", f"{base}/third-party-notices.md"),
        ("published latest source archive", f"{base}/releases/Aetower-source.tar.gz"),
        ("published versioned source archive", f"{base}/releases/Aetower-{version}-{build}-source.tar.gz"),
    ]
    for name, url in urls:
        check_url_reachable(validator, name, url, timeout)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--published", action="store_true", help="validate public release URLs as well")
    parser.add_argument(
        "--require-local-release",
        action="store_true",
        help="fail if dist/Aetower.app or local release artifacts are missing",
    )
    parser.add_argument(
        "--release-env-file",
        default=str(ROOT / ".env.release.local"),
        help="optional release env file to read when variables are not already exported",
    )
    parser.add_argument("--timeout", type=float, default=20.0, help="network timeout for published checks")
    args = parser.parse_args(argv)

    env = load_release_env(Path(args.release_env_file))
    validator = ClaimsValidator()
    try:
        context = release_context(env)
    except (ValueError, plistlib.InvalidFileException, OSError) as error:
        validator.fail("release metadata", str(error))
        validator.print_summary()
        return 1

    check_history_retention(validator)
    check_mcp_default_tool_safety(validator)
    check_published_tool_count(validator)
    check_outbound_defaults(validator)
    check_storage_materialized_workflow(validator)
    check_local_release_artifacts(validator, context, args.require_local_release)
    if args.published:
        check_published_release_assets(validator, context, args.timeout)

    validator.print_summary()
    return 1 if validator.failures else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
