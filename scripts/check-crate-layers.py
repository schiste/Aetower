"""Check production Cargo edges, including target-specific and inherited dependencies."""
from graphlib import TopologicalSorter
from pathlib import Path
import tomllib


# Lower layers may not depend on their callers. Same-layer links still require a DAG.
LAYERS = (
    "time model policy identity attribution friction history regression",
    "byte-format diagnostics collector gpu sensors reputation",
    "persistence telemetry",
    "core mcp",
    "cli ffi helper bench",
)


def graph(root):
    edges = {}
    workspace = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]
    for member in workspace["members"]:
        manifest = tomllib.loads((root / member / "Cargo.toml").read_text())
        deps = set()
        for table in (manifest, *manifest.get("target", {}).values()):
            for group in ("dependencies", "build-dependencies"):
                for name, spec in table.get(group, {}).items():
                    if isinstance(spec, dict) and spec.get("workspace"):
                        spec = workspace["dependencies"][name]
                    deps.add(spec.get("package", name) if isinstance(spec, dict) else name)
        edges[manifest["package"]["name"]] = deps
    return edges


def validate(edges):
    TopologicalSorter(edges).prepare()
    rank = {"aetower-" + name: i for i, layer in enumerate(LAYERS) for name in layer.split()}
    rank["uniffi-bindgen-swift"] = len(LAYERS) - 1
    for name, deps in edges.items():
        if name not in rank:
            raise ValueError(f"{name} needs a layer in {__file__}")
        for dependency in sorted(deps & edges.keys()):
            if (rank[dependency] > rank[name] or
                    (rank[name] == rank[dependency] and rank[name] >= 3)):
                raise ValueError(f"{name} must not depend on {dependency}")
    if edges.get("aetower-byte-format"):
        raise ValueError("aetower-byte-format must remain dependency-free")
    for domain in LAYERS[0].split():
        name = "aetower-" + domain
        allowed = {"serde", "smallvec"}
        if domain in {"identity", "attribution", "friction", "history", "regression"}:
            allowed.add("aetower-model")
        if domain == "attribution":
            allowed.add("aetower-identity")
        unexpected = edges[name] - allowed
        if unexpected:
            raise ValueError(f"{name} must not depend on {sorted(unexpected)}")


if __name__ == "__main__":
    validate(graph(Path(__file__).resolve().parents[1] / "rust"))
