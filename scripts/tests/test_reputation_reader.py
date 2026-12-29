"""Reputation hashing must bound the stream even if a file changes after stat."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-reputation/src/lib.rs"


def check_reader(source):
    checks = {
        "nonblocking open": r"\.custom_flags\(libc::O_NONBLOCK\)",
        "regular files only": r"\.is_file\(\)",
        "bounded read": r"\.take\(\w+\s*\+\s*1\)",
        "exact length check": r"\.limit\(\)\s*(?:==|!=)\s*1",
    }
    missing = [name for name, pattern in checks.items() if not re.search(pattern, source)]
    if missing:
        raise AssertionError(f"reputation hash requires {', '.join(missing)}")


class ReputationReaderTests(unittest.TestCase):
    def test_hash_stream(self):
        source = SOURCE.read_text()
        check_reader(source[source.index("pub fn hash_file("):source.index("fn hex_digest(")])

    def test_rejects_metadata_only_bound(self):
        with self.assertRaisesRegex(AssertionError, "bounded read"):
            check_reader("if metadata.len() > MAX_HASHED_FILE_BYTES { return None } file.read(buf)")
