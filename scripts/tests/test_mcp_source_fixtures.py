"""Keep the shared MCP fixtures in the crate's private test module."""

from pathlib import Path
import re
import unittest


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"
TEST_MODULE = "#[cfg(test)]\nmod tests {"
IMPLEMENTATION = re.compile(r"\bimpl(?:\s*<[^>]+>)?\s+AetowerMcpDataSource\s+for\b")


def check(lib, fixtures):
    production, marker, tests = lib.partition(TEST_MODULE)
    if not marker or IMPLEMENTATION.search(production) or re.search(r"\bmod sources;", production):
        raise AssertionError("MCP fixture implementations must be test-only")
    if len(IMPLEMENTATION.findall(tests + "\n" + fixtures)) != 1:
        raise AssertionError("share a single data-source implementation across the server fixtures")
    if "mod sources;" not in tests or not IMPLEMENTATION.search(fixtures):
        raise AssertionError("keep the shared implementation in tests/sources.rs")


class McpSourceFixtures(unittest.TestCase):
    def test_server_fixtures(self):
        fixtures = SRC / "tests/sources.rs"
        check((SRC / "lib.rs").read_text(), fixtures.read_text() if fixtures.exists() else "")

    def test_rejects_repeated_or_production_fixtures(self):
        lib = TEST_MODULE + "\n    mod sources;\n}"
        shared = "impl<T: Fixture> AetowerMcpDataSource for T {}"
        check(lib, shared)
        duplicate = "impl AetowerMcpDataSource for Extra {}"
        with self.assertRaisesRegex(AssertionError, "single data-source"):
            check(lib.replace("mod sources;", "mod sources;\n" + duplicate), shared)
        with self.assertRaisesRegex(AssertionError, "test-only"):
            check(shared + "\n" + lib, "")
        with self.assertRaisesRegex(AssertionError, "test-only"):
            check("mod sources;\n" + lib, shared)
