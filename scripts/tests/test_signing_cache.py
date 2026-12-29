"""Screen signing cache identity, retention and shared probes before compiling Rust."""

from pathlib import Path
import re
import unittest


SIGNING = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src/adapters/signing.rs"


def issues(source):
    source = source.split("#[cfg(test)]", 1)[0]
    if not re.search(r"HashMap<ExecutableIdentity,\s*Slot>", source):
        yield "cache verdicts by executable identity"
    for field in ("dev", "ino", "size", "mtime", "mtime_nsec", "ctime", "ctime_nsec"):
        if f".{field}()" not in source:
            yield f"include file {field} in the identity"
    if not re.search(r"lookup\(path\).*?ExecutableIdentity::read\(path\)", source, re.S):
        yield "revalidate the executable after codesign"
    if "OnceLock" not in source or ".get_or_init(" not in source:
        yield "share in-flight probes"
    if ">= CAPACITY" not in source or ">= SIGNING_TTL" not in source:
        yield "bound retained signatures and expire old verdicts"


class SigningCacheTests(unittest.TestCase):
    def test_signing_cache(self):
        found = list(issues(SIGNING.read_text()))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_path_cache_and_missing_recheck(self):
        bad = "struct Cache(HashMap<String, Verdict>); ExecutableIdentity::read(path); lookup(path)"
        found = list(issues(bad))
        self.assertIn("cache verdicts by executable identity", found)
        self.assertIn("revalidate the executable after codesign", found)
        self.assertIn("share in-flight probes", found)
        self.assertIn("bound retained signatures and expire old verdicts", found)
