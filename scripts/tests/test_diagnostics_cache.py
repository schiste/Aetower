"""Keep diagnostic log reuse local to the store that orders its writes."""

from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-diagnostics/src"


def check_store(source):
    def body(signature):
        start = source.index(signature)
        return re.sub(r"\s+", "", source[start:source.index("\n    }", start)])

    read = body("fn read_recent(")
    if not re.search(r"self\.flush\(\)\.is_ok\(\).*self\.tail\.read\(", read):
        raise AssertionError("validate the per-store diagnostics tail after flush")
    for method, write in (("append", "self.try_append("), ("clear", "PersistCommand::Clear(")):
        code = body(f"fn {method}(&mut self")
        if "self.tail.invalidate()" not in code.partition(write)[0]:
            raise AssertionError(f"{method} must invalidate the diagnostics tail before writing")


def check_scope(source):
    if re.search(
        r"\bstatic\s+(?:mut\s+)?\w+\s*:[^=;]*\b"
        r"(?:\w*Cache|Mutex|RwLock|HashMap|BTreeMap|DashMap|VecDeque|DiagnosticsEvent)\b",
        source,
    ):
        raise AssertionError("a shared static could leak diagnostic rows between stores")
    if re.search(r"(?:with_capacity|reserve(?:_exact)?)\([^;]*\blimit\b", source):
        raise AssertionError("do not preallocate from a caller's limit")


class DiagnosticsCacheTests(unittest.TestCase):
    def test_persistence(self):
        check_store((SOURCE / "lib.rs").read_text())
        for path in SOURCE.rglob("*.rs"):
            check_scope(path.read_text())

    def test_rejects_repeated_scan(self):
        with self.assertRaisesRegex(AssertionError, "after flush"):
            check_store("fn read_recent() { self.flush().ok(); BufReader::new(file)\n    }")

    def test_rejects_process_cache(self):
        check_scope("static HEADERS: &[&str] = &[\"time\", \"level\"];")
        with self.assertRaisesRegex(AssertionError, "between stores"):
            check_scope("static LOGS: OnceLock<Mutex<HashMap<String, Tail>>> = OnceLock::new();")
