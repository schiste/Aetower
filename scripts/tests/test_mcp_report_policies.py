"""MCP report decoding and optional storage refresh have one owner each."""
from pathlib import Path
import re
import unittest


TOOLS = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/tools"


def check_report_decoder(shared, repository, storage):
    if not re.search(r"\bfn\s+parse_report_json\s*\(", shared):
        raise AssertionError("MCP report JSON must be decoded in tools/mod.rs")
    for domain, source in (("repository", repository), ("storage", storage)):
        # A scan acknowledgement is an optional attachment. Its failure leaves
        # the cached report usable and follows a different error contract.
        source = re.sub(r"(?ms)^    fn start_optional_refresh\(.*?^    \}", "", source)
        if not re.search(r"\bparse_report_json\s*\(", source) or re.search(
            r"\bserde_json::from_str\b", source
        ):
            raise AssertionError(f"{domain} reports must use the shared MCP decoder")


def check_refresh(source):
    for name in ("refresh", "background_scan", "refresh_mode", "dirty_paths"):
        declarations = re.findall(rf"(?m)^\s*{name}\s*:\s*(?:bool|String|Vec<String>)\s*,", source)
        if len(declarations) != 1:
            raise AssertionError(f"Declare storage option {name} once for all cache-first tools")
    if len(re.findall(r"\brefresh\s*\|\|\s*\w+\.background_scan\b", source)) != 1:
        raise AssertionError("Resolve the two storage refresh aliases at a single call site")


class McpReportPolicyTests(unittest.TestCase):
    def test_shared_parser(self):
        check_report_decoder(*(TOOLS.joinpath(f"{name}.rs").read_text() for name in ("mod", "repository", "storage")))

    def test_shared_refresh(self):
        check_refresh((TOOLS / "storage.rs").read_text())

    def test_rejects_repeated_policies(self):
        shared = "fn parse_report_json(json: &str) {}"
        report = "parse_report_json(json)"
        with self.assertRaisesRegex(AssertionError, "repository"):
            check_report_decoder(shared, report + "\nserde_json::from_str::<Value>(json)", report)
        with self.assertRaisesRegex(AssertionError, "refresh"):
            check_refresh("refresh: bool,\nrefresh: bool,")
