from graphlib import CycleError
from pathlib import Path
import re
import runpy
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
NON_CODE = runpy.run_path(ROOT / "scripts/check-rust-reachability.py")["NON_CODE"]
MCP_FORBIDDEN = {
    "reports": re.compile(
        r"\b(?:tool_json|tool_response|tool_error|jsonrpc_error|extract_tool_error_message)"
        r"\s*(?:::<[^>]+>\s*)?\("
    ),
    "tools": re.compile(
        r"\b(?:rusqlite|sqlx|diesel|reqwest|ureq|aws_sdk_\w+)\s*::"
        r"|\bConnection\s*::\s*open\w*\s*\("
        r"|\.\s*(?:query_row|query_map|execute_batch)\s*\("
        r"|\b(?:db|conn|connection)\s*\.\s*(?:query|execute|prepare)\s*\("
    ),
}


def mcp_violations(layer, source):
    code = NON_CODE.sub(lambda m: "\n" * m[0].count("\n"), source)
    return [
        (code.count("\n", 0, match.start()) + 1, match[0])
        for match in MCP_FORBIDDEN[layer].finditer(code)
    ]


LAYERS = runpy.run_path(ROOT / "scripts/check-crate-layers.py")
graph = LAYERS["graph"]
validate = LAYERS["validate"]


class RustLayersTests(unittest.TestCase):
    def test_mcp_boundaries(self):
        src = ROOT / "rust/crates/aetower-mcp/src"
        violations = []
        for layer in MCP_FORBIDDEN:
            for path in sorted((src / layer).rglob("*.rs")):
                for line, call in mcp_violations(layer, path.read_text()):
                    violations.append(f"{path.relative_to(ROOT)}:{line}: {call}")
        self.assertFalse(violations, "\n".join(violations))

    def test_mcp_layer_examples(self):
        for name in ("tool_json", "tool_response", "tool_error", "jsonrpc_error"):
            self.assertTrue(mcp_violations("reports", f"crate::{name}(report)"))
        for call in ("conn.execute(sql)", "db.query_row(sql)", "reqwest::get(url)", "sqlx::query(sql)"):
            self.assertTrue(mcp_violations("tools", call))
        self.assertFalse(mcp_violations("reports", '// tool_error()\nserde_json::to_value("tool_json(")'))
        self.assertFalse(mcp_violations("tools", "tool_json(data_source.latest_snapshot()?)"))

    def test_domain_dependencies(self):
        edges = graph(Path(__file__).parents[2] / "rust")
        validate(edges)
        edges["aetower-identity"].add("aetower-collector")
        with self.assertRaisesRegex(ValueError, "aetower-collector"):
            validate(edges)

    def test_format_policy_is_dependency_free(self):
        edges = graph(ROOT / "rust")
        edges["aetower-byte-format"] = set()
        validate(edges)
        edges["aetower-byte-format"].add("serde")
        with self.assertRaisesRegex(ValueError, "aetower-byte-format"):
            validate(edges)

    def test_infrastructure_cannot_depend_on_mcp(self):
        edges = graph(ROOT / "rust")
        edges["aetower-reputation"].add("aetower-mcp")
        with self.assertRaisesRegex(ValueError, "aetower-reputation.*aetower-mcp"):
            validate(edges)

    def test_target_build_dependencies_resolve_workspace_aliases(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Cargo.toml").write_text(
                '[workspace]\nmembers=["lib"]\n[workspace.dependencies]\n'
                'runtime={package="aetower-core", path="core"}\n'
            )
            (root / "lib").mkdir()
            (root / "lib/Cargo.toml").write_text(
                '[package]\nname="aetower-model"\n[target.arm.build-dependencies]\n'
                'runtime.workspace=true\n'
            )
            self.assertEqual(graph(root), {"aetower-model": {"aetower-core"}})

    def test_cycles(self):
        with self.assertRaises(CycleError):
            validate({"a": {"b"}, "b": {"a"}})
