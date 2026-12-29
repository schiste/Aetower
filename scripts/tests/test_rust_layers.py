from graphlib import TopologicalSorter, CycleError
from pathlib import Path
import re
import runpy
import tomllib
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


def graph(root):
    edges = {}
    workspace = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]
    for member in workspace["members"]:
        manifest = tomllib.loads((root / member / "Cargo.toml").read_text())
        deps = set()
        for table in (manifest, *manifest.get("target", {}).values()):
            for group in ("dependencies", "build-dependencies"):
                for name, spec in table.get(group, {}).items():
                    deps.add(spec.get("package", name) if isinstance(spec, dict) else name)
        edges[manifest["package"]["name"]] = deps
    return edges


def validate(edges):
    TopologicalSorter(edges).prepare()
    for name in ("model", "policy", "time", "identity", "attribution", "friction", "history", "regression"):
        allowed = {"serde", "smallvec"}
        if name in {"identity", "attribution", "friction", "history", "regression"}:
            allowed.add("aetower-model")
        if name == "attribution":
            allowed.add("aetower-identity")
        unexpected = edges["aetower-" + name] - allowed
        if unexpected:
            raise ValueError(f"{name} must not depend on {sorted(unexpected)}")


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

    def test_cycles(self):
        with self.assertRaises(CycleError):
            validate({"a": {"b"}, "b": {"a"}})
