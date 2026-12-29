"""Guard MCP history sampling limits and the health and quality projections."""

from pathlib import Path
import re
import unittest


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"


def compact(source):
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))


def check_page_budget(source):
    code = compact(source)
    if not re.search(
        r"letpage_limit=(?:remaining|\(max_snapshots-rows\.len\(\)\))\.min\(256\)asu32;"
        r"letpage=load\(before_cursor,page_limit\)\?;",
        code,
    ):
        raise AssertionError("request at most the remaining snapshot budget on each page")
    if "letpage_limit=remaining." in code and "remaining-=1;" not in code:
        raise AssertionError("count all visited snapshots against the remaining budget")


def check_investigation_loader(source, tool):
    if "load_investigation_endpoints(" not in tool or "load_history_snapshots(" in tool:
        raise AssertionError("keep only the two investigation endpoints")
    loader = compact(source.split("fn load_investigation_endpoints(")[1].split("\n}")[0])
    if "visit_history_pages(" not in loader or "collect_history_pages(" in loader:
        raise AssertionError("select investigation endpoints as history pages arrive")


def check_quality_loader(handler):
    if "load_history_quality_points(" not in handler or "load_history_snapshots" in handler:
        raise AssertionError("project history quality points before accumulating pages")


def check_reboot_loader(source):
    loader = compact(source.split("fn build_reboot_report(")[1].split("\n}")[0])
    if "load_history_snapshots" in loader or not re.search(
        r"collect_history_pages\(.*RebootPoint::from,?\)", loader
    ):
        raise AssertionError("retain reboot points instead of full history snapshots")
    point = source.split("struct RebootPoint {")[1].split("}")[0]
    if re.search(r"(?:System|Host|Entity)Snapshot", point):
        raise AssertionError("reboot points must not retain snapshot payloads")
    projection = compact(source.split("impl From<SystemSnapshot> for RebootPoint")[1].split("\n}")[0])
    if ".take(5)" not in projection:
        raise AssertionError("retain only the five displayed entity names")


class HistoryProjectionTests(unittest.TestCase):
    def test_investigation_endpoints(self):
        check_investigation_loader(
            (SRC / "reports/history.rs").read_text(),
            (SRC / "tools/snapshot.rs").read_text(),
        )

    def test_rejects_all_investigation_snapshots(self):
        with self.assertRaisesRegex(AssertionError, "two investigation endpoints"):
            check_investigation_loader("", "load_history_snapshots(source, start, end, limit)")

    def test_reboot_projection(self):
        check_reboot_loader((SRC / "reports/history.rs").read_text())

    def test_rejects_reboot_full_snapshots(self):
        with self.assertRaisesRegex(AssertionError, "reboot points"):
            check_reboot_loader("fn build_reboot_report() { load_history_snapshots(source)\n}")

    def test_limit_and_projection(self):
        source = (SRC / "reports/history.rs").read_text()
        check_page_budget(source)
        quality = compact(source.split("fn load_history_quality_points(")[1].split("\n}")[0])
        self.assertRegex(quality, r"collect_history_pages\(.*HistoryQualityPoint::from,?\)")
        point = source.split("struct HistoryQualityPoint {")[1].split("}")[0]
        self.assertNotIn("Snapshot", point)

    def test_health_and_quality(self):
        source = (SRC / "tools/history.rs").read_text()
        for name in ("tool_history_store_health", "tool_history_data_quality"):
            with self.subTest(tool=name):
                check_quality_loader(compact(source.split(f"fn {name}(")[1].split("\n    }")[0]))

    def test_rejects_full_page_and_snapshot_loads(self):
        with self.assertRaisesRegex(AssertionError, "remaining"):
            check_page_budget("let page_limit = 256u32; let page = load(before_cursor, page_limit)?;")
        with self.assertRaisesRegex(AssertionError, "quality points"):
            check_quality_loader("load_history_snapshots_raw(source, start, end, limit)")
