"""Prevent hot entity matching from renormalizing every helper process."""
from pathlib import Path
import unittest


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"


def check_match(source):
    if "helper_process_matches(" in source:
        raise AssertionError("index helper names on sample arrival, not per entity/process pair")
    if "Option<Arc<helper_processes::HelperProcesses>>" not in source:
        raise AssertionError("share the helper index without cloning all sockets")
    body = source.split("pub fn enrich_entities(", 1)[1].split("\n    }", 1)[0]
    if "helper.matching(entity)" not in body or "HelperProcesses::new" in body:
        raise AssertionError("reuse the prepared sample while enriching entities")


class HelperMatchCostTests(unittest.TestCase):
    def test_hot_match(self):
        check_match((CORE / "adapters.rs").read_text())

    def test_regression(self):
        with self.assertRaisesRegex(AssertionError, "index helper names"):
            check_match("processes.iter().find(|p| helper_process_matches(entity, p))")
