"""Keep common engine, adapter and benchmark projections in one place."""

import re
import unittest
from pathlib import Path


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"


def lines(source, pattern):
    return [1 + source.count("\n", 0, m.start()) for m in re.finditer(pattern, source)]


def production(module):
    sources = [CORE / f"{module}.rs"]
    if module == "engine":
        sources.extend(sorted((CORE / module).rglob("*.rs")))
    return "\n".join(source.read_text().split("mod tests {", 1)[0] for source in sources)


class CoreProjectionTests(unittest.TestCase):
    def test_collector_and_pipeline_diagnostics_have_one_projection(self):
        source = production("engine")
        for field in ("collect_host_refresh_millis", "collect_process_refresh_pid_count",
                      "collect_process_refresh_refreshed_memory", "identity_millis", "friction_millis"):
            with self.subTest(field=field):
                found = lines(source, rf'\.field\(\s*"{field}"')
                self.assertEqual(len(found), 1, f"engine.rs:{found} projects {field}")

    def test_adapter_context_defaults(self):
        # Context literals must name the kind through the shared constructor.
        source = production("adapters")
        contexts = re.findall(r"adapter_context:\s*Some\(AdapterContextSnapshot\s*\{(.*?)\}\)", source, re.S)
        self.assertTrue(contexts)
        for context in contexts:
            self.assertRegex(context, r"\.\.empty_adapter_context\(AdapterContextKind::")

    def test_context_components_do_not_duplicate_zero_process_metadata(self):
        source = production("adapters")
        found = lines(source, r"memory_physical_footprint_bytes: 0,\s*cwd: None,\s*user: None,\s*thread_count: 0,")
        self.assertFalse(found, f"adapters.rs:{found} repeats empty process metadata")

    def test_chau7_optional_metadata(self):
        source = production("adapters")
        found = lines(source, r"pending_approval_description:\s*session_state")
        self.assertEqual(len(found), 1, f"adapters.rs:{found} projects pending approval")

    def test_warmup_and_measurement_share_host_projection(self):
        source = production("bench")
        found = lines(source, r"battery_health:\s*\w+(?:\.host)?\.battery_health\.clone\(")
        self.assertEqual(len(found), 1, f"bench.rs:{found} projects battery health")
        self.assertEqual(len(lines(source, r"benchmark_host\(&raw\.host\)")), 2)
