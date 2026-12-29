#!/usr/bin/env python3
"""Check authored runtime code separately for Rust and Swift.

The original full-tree delta check still compares tests and rejects new clones.
The absolute production budgets must not be diluted by adding test coverage.
"""

from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
# Only strip rustfmt-style, standalone cfg(test) modules and functions.
# Requiring the matching indent prevents eating the next production item.
TEST_BODY = re.compile(
    r"^(?P<i>[ \t]*)#\[cfg\(test\)\][ \t]*\n(?P=i)"
    r"(?:mod \w+ |(?:pub(?:\(\w+\))? )?fn \w+\([^{};]*?)\{[ \t]*\n"
    r".*?^(?P=i)\}[ \t]*$",
    re.MULTILINE | re.DOTALL,
)


def copy_runtime(source, destination):
    for path in source.rglob("*.rs"):
        relative = path.relative_to(source)
        if "tests" in relative.parts or relative.name.endswith("_tests.rs"):
            continue
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(TEST_BODY.sub("", path.read_text()))


def check(language, *paths):
    return subprocess.run([
        "jscpd", "--format", language, "--min-tokens", "60", "--threshold", "2",
        "--silent", *paths,
    ], cwd=ROOT, check=False).returncode


def main():
    with tempfile.TemporaryDirectory() as scratch:
        copy_runtime(ROOT / "rust/crates", Path(scratch))
        rust = check("rust", scratch)
    swift = check("swift", "macos/Sources/AetowerApp", "macos/Sources/AetowerUI", "macos/Sources/AetowerBridge")
    return rust or swift


if __name__ == "__main__":
    raise SystemExit(main())
