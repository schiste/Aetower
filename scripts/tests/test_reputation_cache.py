"""Reputation must follow the signed file and current consent, never a path alone."""

from pathlib import Path
import re
import unittest


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"


def compact(source):
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))


def check_cache(source):
    code = compact(source)
    if "HashMap<String," in code or "HashMap<ExecutableIdentity," not in code:
        raise AssertionError("key reputation entries by the verified executable identity")
    for token in ("CAPACITY", "FOUND_TTL", "UNKNOWN_TTL", "expires_at", "last_used"):
        if token not in code:
            raise AssertionError(f"reputation cache lacks {token}")


def check_hash(source):
    worker = compact(source).partition(".spawn(move||{")[2]
    before, _, after = worker.partition("hash(&path)?")
    if "ExecutableIdentity::read(&path)" not in before or (
        "ExecutableIdentity::read(&path)" not in after.partition("request(&sha256)")[0]
    ):
        raise AssertionError("verify the signed executable before and after hashing")


def check_publication(source):
    code = compact(source)
    if not re.search(
        r"signing\.enrich\(entity\).*?candidates\.verify\(entities\);"
        r"letmutguard=self\.state\.lock\(\);.*?reputation\.enrich\(",
        code,
    ):
        raise AssertionError("recheck signing identities outside the adapter lock before publication")


class ReputationCacheTests(unittest.TestCase):
    def test_cache(self):
        check_cache((CORE / "adapters/reputation.rs").read_text().split("#[cfg(test)]")[0])

    def test_hash_identity(self):
        check_hash((CORE / "adapters/reputation.rs").read_text())

    def test_publication(self):
        check_publication((CORE / "adapters.rs").read_text())

    def test_rejects_stale_results(self):
        with self.assertRaisesRegex(AssertionError, "identity"):
            check_cache("cache: HashMap<String, BinaryReputation>")
        with self.assertRaisesRegex(AssertionError, "after hashing"):
            check_hash(".spawn(move || { ExecutableIdentity::read(&path)?; hash(&path)?; request(&sha256) })")
        with self.assertRaisesRegex(AssertionError, "outside"):
            check_publication("signing.enrich(entity); let mut guard = self.state.lock(); candidates.verify(entities); reputation.enrich()")
