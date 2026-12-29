"""MCP tools/list should share the schema of each common storage option."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/tools/descriptors.rs"
STORAGE_OPTIONS = ("refresh", "background_scan", "refresh_mode", "throttle_hint", "dirty_paths")


def check_storage_options(source):
    # Scorecard refresh bypasses the repository cache, independent of storage scans.
    source = re.sub(r'(?s)"aetower_repository_scorecard".*?AetowerMcpServer::tool_repository_scorecard', "", source)
    for name in STORAGE_OPTIONS:
        declarations = re.findall(rf'\b(?:string|boolean|string_array|raw)\s*\(\s*"{name}"', source)
        if len(declarations) != 1:
            raise AssertionError(f"Share the storage descriptor for {name} across tools")


def check_integer_schema(source):
    if len(re.findall(r'"type"\s*:\s*"integer"', source)) != 1:
        raise AssertionError("Signed and unsigned bounds must use one integer schema builder")


class StorageDescriptorTests(unittest.TestCase):
    def test_shared_storage_options(self):
        check_storage_options(SOURCE.read_text())

    def test_shared_integer_schema(self):
        check_integer_schema(SOURCE.read_text())

    def test_rejects_duplicate_declarations(self):
        source = "\n".join(f'string("{key}")' for key in STORAGE_OPTIONS)
        check_storage_options(source)
        with self.assertRaisesRegex(AssertionError, "background_scan"):
            check_storage_options(source + '\nboolean("background_scan", Some(true))')
        with self.assertRaisesRegex(AssertionError, "integer"):
            check_integer_schema('json!({"type": "integer"})\n' * 2)
