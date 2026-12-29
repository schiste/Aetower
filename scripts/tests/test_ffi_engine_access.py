"""Screen FFI lock scope, ordering and teardown before compiling Rust."""

import re
import unittest
from pathlib import Path


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-ffi/src"


def method(source, name):
    return source.partition(f"fn {name}(")[2].partition("\n    }")[0]


def issues(ffi, access):
    if "Mutex<Engine>" in ffi or "RwLock<Engine>" not in access:
        yield "share the engine lifetime lock across independent readers"
    if '.expect("engine lock poisoned")' in ffi + access:
        yield "handle poisoned engine guards at the boundary"
    if not re.search(r"self\.effects\s*\.lock\(\).*?self\.read\(\)\?", access, re.S):
        yield "serialize effects before taking a shared guard"
    if not re.search(r"self\.effects\s*\.lock\(\)\s*\.unwrap_or_else\(PoisonError::into_inner\)", access):
        yield "an interrupted effect must not disable later consent changes"
    if "let _ = self.with_effect" in access:
        yield "report skipped updates"
    if not re.search(r"self\.stop_local_mcp_server\(\);\s*self\.inner\.stop\(\)", ffi):
        yield "drain MCP clients before exclusive shutdown"
    if access.count(".write()") != 1 or ".write()" not in method(access, "stop"):
        yield "only stop may acquire exclusive engine access"
    exported, _, mcp = ffi.partition("impl AetowerMcpDataSource for MonitorEngineDataSource")
    for surface, source in (("UI", exported), ("MCP", mcp)):
        for name in ("latest_snapshot", "latest_sequence", "history_range_summary", "load_history_page"):
            if ".read()" not in method(source, name):
                yield f"{surface} {name} must use shared access"
    for name in (
        "set_capability_state", "update_frontmost_app_state", "clear_frontmost_app_state",
        "configure_chromium_endpoint", "update_browser_tab_context", "configure_docker_socket_path",
        "configure_privileged_helper", "set_fan_min_rpm", "reset_fan_auto", "configure_chau7_endpoint",
        "set_binary_reputation_config", "configure_telemetry", "verify_telemetry_export",
        "configure_runtime_collection", "stop_agent_session", "maintain_history_store",
        "clear_history", "clear_diagnostics", "record_diagnostics_event", "update_ui_lag_metrics",
    ):
        if not re.search(r"\.(?:update|command|with_effect)\(", method(exported, name)):
            yield f"{name} must remain ordered"
    for name in ("record_diagnostics_event", "record_mcp_runtime_observation"):
        if ".update(" not in method(mcp, name):
            yield f"MCP {name} must remain ordered"


class FfiEngineAccessTests(unittest.TestCase):
    def test_shared_lifetime_and_ordered_effects(self):
        path = SOURCE / "engine_access.rs"
        found = list(issues((SOURCE / "lib.rs").read_text(), path.read_text() if path.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_exclusive_snapshot_and_unordered_helper(self):
        bad = "fn latest_snapshot() { self.inner.lock() }\n    }\nfn set_fan_min_rpm() { self.inner.read() }"
        found = list(issues(bad, ""))
        self.assertIn("UI latest_snapshot must use shared access", found)
        self.assertIn("set_fan_min_rpm must remain ordered", found)

    def test_synthetic_reversed_order(self):
        bad = "let engine = self.read()?; let effect = self.effects.lock()?;"
        self.assertIn("serialize effects before taking a shared guard", issues("", bad))
