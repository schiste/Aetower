"""Guard the repository scorecard cache's publication and sharing boundaries."""
from pathlib import Path
import re
import unittest


MODULE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/repository_scorecard"


def compact(source):
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))


def check_publication(source):
    code = compact(source)
    if "fs::write(" in code or not re.search(r"\.create_new\(true\).*?fs::rename\(", code):
        raise AssertionError("publish complete scorecard records by atomic sibling rename")
    if not all(token in code for token in ("MAX_RECORDS", "prune(", "fs::remove_file(")):
        raise AssertionError("bound owned scorecard files on publication")


def check_identity(source):
    code = compact(source)
    for field in ("repo_root", "remote_url", "commit_sha", "requested_mode"):
        if not re.search(rf"\.{field}(?:==|!=)\w+\.{field}", code):
            raise AssertionError(f"validate the scorecard record's {field} before reuse")


def check_sharing(source):
    code = compact(source)
    if not re.search(r"structRequestKey\{[^}]*timeout:Duration,[^}]*refresh:bool", code):
        raise AssertionError("separate scorecard requests by timeout and refresh")
    if ".get_or_init(" not in code or "OnceLock<Arc<RepositoryScorecardReport>>" not in code:
        raise AssertionError("share simultaneous matching scorecard requests")


class ScorecardCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = MODULE.with_suffix(".rs").read_text().partition("\n#[cfg(test)]\nmod tests")[0]
        cache = MODULE / "cache.rs"
        cls.code = source + (cache.read_text() if cache.exists() else "")

    def test_publication(self):
        check_publication(self.code)

    def test_identity(self):
        check_identity(self.code)

    def test_sharing(self):
        check_sharing(self.code)

    def test_rejects_regressions(self):
        with self.assertRaisesRegex(AssertionError, "atomic"):
            check_publication("fs::write(scorecard_cache_file(dir, key), json)")
        with self.assertRaisesRegex(AssertionError, "bound owned"):
            check_publication("opts.create_new(true); fs::rename(tmp, path)")
        with self.assertRaisesRegex(AssertionError, "repo_root"):
            check_identity("record.schema_version == 1")
        with self.assertRaisesRegex(AssertionError, "timeout"):
            check_sharing("struct RequestKey { cache_dir: PathBuf, key: String }")
