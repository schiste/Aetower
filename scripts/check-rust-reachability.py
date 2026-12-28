"""Fast zero-reference screen for Aetower. Clippy still checks private reachability."""

from collections import Counter
from pathlib import Path
import re
import string
import sys
import tomllib

# Ignore examples, diagnostics and serialized keys. Keep line offsets for reports.
NON_CODE = re.compile(
    r'//[^\n]*|/\*.*?\*/|r(#+)".*?"\1|"(?:\\.|[^"\\])*"|\'"\'',
    re.S,
)
PUBLIC = re.compile(
    r"pub\s+(?:(?:async|unsafe|const)\s+)*"
    r"(?:fn|struct|enum|trait|type|const|static)\s+(\w+)"
)
ALLOW = re.compile(r"#\s*!?\s*\[\s*allow\s*\([^)]*\bdead_code\b")


# Splitting translated bytes is cheaper than a regex match per identifier.
SEPARATORS = bytes.maketrans(
    string.punctuation.replace("_", "").encode(), b" " * (len(string.punctuation) - 1)
)


def private_forwarders(src):
    # Only conventional, private, top-level modules. Public re-exports
    # and modules defining additional items have separate API semantics.
    root = src / "lib.rs"
    if not root.is_file():
        return
    code = NON_CODE.sub(" ", root.read_text())
    for name in re.findall(r"^mod\s+(\w+)\s*;", code, re.M):
        module = src / f"{name}.rs"
        if module.is_file() and re.fullmatch(
            r"\s*pub\s+use\s+\w+\s*::\s*\*\s*;\s*", NON_CODE.sub(" ", module.read_text())
        ):
            yield module


def check(root):
    counts = Counter()
    exports = []
    issues = []
    workspace = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]
    unused_shared = set(workspace.get("dependencies", {}))
    for member in workspace["members"]:
        crate = root / member
        manifest = crate / "Cargo.toml"
        config = tomllib.loads(manifest.read_text())
        for module in private_forwarders(crate / "src"):
            # Remaining B2 modules are removed in the next bounded batch.
            if crate.name == "aetower-core" and module.stem in {"collector", "history"}:
                continue
            issues.append(f"{module}: replace private wildcard forwarder with a crate alias")
        names = Counter()
        for path in sorted(crate.rglob("*.rs")):
            source = path.read_text()
            code = NON_CODE.sub(lambda m: "\n" * m[0].count("\n"), source)
            names.update(code.encode().translate(SEPARATORS).split())
            for match in ALLOW.finditer(code):
                line = code.count("\n", 0, match.start()) + 1
                issues.append(f"{path}:{line}: remove dead_code suppression")
            # Swift callers use generated camelCase names outside the Rust graph.
            if crate.name != "aetower-ffi":
                for match in PUBLIC.finditer(code):
                    if match.start() and code[match.start() - 1].isalnum():
                        continue
                    exports.append((match[1], path, code, match.start()))
        counts.update(names)
        for table in (config, *config.get("target", {}).values()):
            for group in ("dependencies", "dev-dependencies", "build-dependencies"):
                for dep, spec in table.get(group, {}).items():
                    if isinstance(spec, dict) and spec.get("workspace"):
                        unused_shared.discard(dep)
                    if dep.replace("-", "_").encode() not in names:
                        issues.append(f"{manifest}: unreferenced {group} entry {dep}")
    for dep in sorted(unused_shared):
        issues.append(f"{root}/Cargo.toml: unused workspace dependency {dep}")
    for name, path, code, start in exports:
        if counts[name.encode()] == 1:
            line = code.count("\n", 0, start) + 1
            issues.append(f"{path}:{line}: unreferenced export {name}")
    return issues


if __name__ == "__main__":
    errors = check(Path(__file__).resolve().parents[1] / "rust")
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(bool(errors))
