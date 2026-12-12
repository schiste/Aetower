"""Keep generator and test-only features out of the shipped Rust crates."""
from pathlib import Path
import sys
import tomllib


def issues(root):
    workspace = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]
    shared = workspace["dependencies"]
    limits = {
        "time": {"parsing", "macros"},
        "image": {"jpeg", "png"},
        "uniffi": set(),
    }
    for member in workspace["members"]:
        manifest = root / member / "Cargo.toml"
        package = tomllib.loads(manifest.read_text())
        if package["package"]["name"] in {"uniffi-bindgen-swift", "aetower-bench"}:
            continue
        for table in (package, *package.get("target", {}).values()):
            for name, spec in table.get("dependencies", {}).items():
                local = spec if isinstance(spec, dict) else {}
                name = local.get("package", name)
                if name in {"tempfile", "criterion", "uniffi_bindgen", "uniffi-bindgen-swift"}:
                    yield f"{manifest}: move {name} out of runtime dependencies"
                if name not in limits:
                    continue
                base = shared[name] if local.get("workspace") else {}
                if name in {"image", "uniffi"} and local.get("default-features", base.get("default-features", True)):
                    yield f"{manifest}: disable default {name} features"
                enabled = set(base.get("features", [])) | set(local.get("features", []))
                for feature in sorted(enabled - limits[name]):
                    yield f"{manifest}: unexpected runtime feature {name}/{feature}"


if __name__ == "__main__":
    errors = list(issues(Path(__file__).resolve().parents[1] / "rust"))
    for message in errors:
        print(message, file=sys.stderr)
    sys.exit(bool(errors))
