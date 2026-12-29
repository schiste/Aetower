"""Guard per-tick signing work and the codesign child lifetime."""

from pathlib import Path
import re
import unittest


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
MODULE = CORE / "adapters/signing.rs"


def check_cache(source):
    if re.search(r"(?:signing_cache|cache\.0\.lock\(\))\.(?:clone|to_owned|iter)\(",
                 re.sub(r"\s+", "", source)):
        raise AssertionError("look up active signing paths without copying or scanning the cache")


def check_capture(source):
    if re.search(r"\.\s*(?:output|wait_with_output|read_to_end)\s*\(", source):
        raise AssertionError("avoid unbounded codesign output waits")
    for token in ("set_nonblocking(true)", ".stdout(Stdio::null())", "MAX_DETAILS_BYTES",
                  ".try_wait()", ".kill()", ".wait()", "TimedOut"):
        if token not in source:
            raise AssertionError(f"codesign capture is missing {token}")


class SigningBudgetTests(unittest.TestCase):
    def test_hot_path(self):
        source = (CORE / "adapters.rs").read_text()
        check_cache(source)
        check_cache(MODULE.read_text().split("#[cfg(test)]")[0])
        self.assertIn("Arc::clone(&guard.signing_cache)", source)
        self.assertIn("signing.enrich(entity)", source)

    def test_capture(self):
        source = (CORE / "adapters.rs").read_text()
        old_resolver = source.partition("fn resolve_signing_classification(")[2].partition("\n}")[0]
        capture = MODULE.read_text().split("#[cfg(test)]")[0] if MODULE.exists() else ""
        check_capture(old_resolver + capture)

    def test_rejects_full_cache_work_and_blocking_output(self):
        for expression in ("guard.signing_cache.clone()", "signing_cache .iter()", "self.cache.0.lock().clone()"):
            with self.assertRaisesRegex(AssertionError, "active signing paths"):
                check_cache(expression)
        for expression in ("codesign.output()", "child.wait_with_output()", "stderr.read_to_end(buf)"):
            with self.assertRaisesRegex(AssertionError, "unbounded codesign"):
                check_capture(expression)
