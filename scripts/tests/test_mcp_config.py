"""Keep ambient settings behind the MCP configuration boundary."""
from pathlib import Path
import re
import unittest


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"
ENV_READ = re.compile(r"\benv\s*::\s*(?:\{\s*)?(?:var|var_os|vars|vars_os)\b")


def violations(path):
    source = path.read_text()
    for match in ENV_READ.finditer(source):
        line = source.count("\n", 0, match.start()) + 1
        yield f"{path.relative_to(SRC)}:{line}: read settings in config.rs"


class McpConfigTests(unittest.TestCase):
    def test_environment_boundary(self):
        paths = (
            path for path in sorted(SRC.rglob("*.rs"))
            if path != SRC / "config.rs" and "tests" not in path.relative_to(SRC).parts
        )
        self.assertEqual([issue for path in paths for issue in violations(path)], [])

    def test_detects_ambient_configuration(self):
        for text in ('std::env::var("EXAMPLE")', 'env::var_os("EXAMPLE")', "use std::env::{vars};"):
            self.assertRegex(text, ENV_READ)
        self.assertNotRegex('env!("CARGO_PKG_VERSION")', ENV_READ)
        self.assertNotRegex("std::env::temp_dir()", ENV_READ)
