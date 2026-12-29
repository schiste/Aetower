"""Cross-check rendered MCP surfaces without a socket or running application."""
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
GENERATOR = ROOT / "scripts/generate-mcp-tools-doc.py"
DOC = runpy.run_path(str(GENERATOR))


class ReferenceTests(unittest.TestCase):
    def test_locked_reference(self):
        result = subprocess.run([sys.executable, "-B", str(GENERATOR), "--check"],
                                text=True, capture_output=True, timeout=2)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_equal_counts_do_not_hide_drift(self):
        with patch("subprocess.run", side_effect=AssertionError("unexpected live call")):
            pages = DOC["offline_pages"]()
            self.assertEqual(len(pages), 2)
            for path, expected in pages.items():
                changed = dict(pages)
                changed[path] = expected.replace("aetower_storage_hygiene", "aetower_stale", 1)
                self.assertEqual(DOC["stale_pages"](changed), [path])
            path = ROOT / "docs/mcp-tools.md"
            for token in ("`dirty_paths`", "required", "maximum 64", "default 120"):
                self.assertIn(token, pages[path])
                changed = {**pages, path: pages[path].replace(token, "changed", 1)}
                self.assertEqual(DOC["stale_pages"](changed), [path])

    def test_explicit_forensic_mode_and_omitted_values(self):
        pages = DOC["offline_pages"]()
        text = pages[ROOT / "docs/mcp-tools.md"]
        self.assertIn("uses depth 5 and limit 80", text)
        self.assertIn("fixed limit of 40", text)
        for suffix in ("overview", "actions", "items_page", "repo_detail"):
            entry = text.split("## `aetower_storage_hygiene_" + suffix + "`", 1)[1].split("\n## ", 1)[0]
            self.assertIn("synchronously", entry)
            self.assertNotIn("only affect the optional background refresh", entry)

    def test_array_constraints_and_json_booleans(self):
        schema = {"properties": {
            "dirty_paths": {"type": "array", "items": {"type": "string"}, "maxItems": 64},
            "refresh": {"type": "boolean", "default": False},
        }, "required": ["dirty_paths"]}
        rows = DOC["schema_rows"](schema)
        self.assertIn("array of string", rows[0])
        self.assertIn("maximum 64", rows[0])
        self.assertIn("required", rows[0])
        self.assertIn("default false", rows[1])
