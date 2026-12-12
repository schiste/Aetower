from graphlib import TopologicalSorter, CycleError
from pathlib import Path
import tomllib
import unittest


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
    def test_domain_dependencies(self):
        edges = graph(Path(__file__).parents[2] / "rust")
        validate(edges)
        edges["aetower-identity"].add("aetower-collector")
        with self.assertRaisesRegex(ValueError, "aetower-collector"):
            validate(edges)

    def test_cycles(self):
        with self.assertRaises(CycleError):
            validate({"a": {"b"}, "b": {"a"}})
