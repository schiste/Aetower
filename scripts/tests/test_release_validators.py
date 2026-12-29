"""Check release cache boundaries before running the offline Worker fixture."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


def check_validators(source):
    problems = []
    compact = re.sub(r"\s+", "", re.sub(r"(?m)^\s*//.*", "", source))
    if not all(f'request.headers.has("{name}")' in compact
               for name in ("if-match", "if-unmodified-since")) or (
        "!originOnly?caches.default:null" not in compact
    ):
        problems.append("origin preconditions can reach the shared cache")
    router, _, helper = compact.partition("asyncfunctionmatchRelease(")
    helper = helper.partition("asyncfunctionstore(")[0]
    if "cache.match(" in router or router.count("awaitmatchRelease(") != 2:
        problems.append("unchecked warm or cold partial response")
    if not all(check in helper for check in (
        'get("if-range")', 'hit.headers.get("etag")===validator',
        'origin.headers.get("etag")===validator', "strongMatch", "206", "discard(hit,ctx)",
    )):
        problems.append("require a strong resume validator and retire rejected bytes")
    if problems:
        raise AssertionError(", ".join(problems))


class ReleaseValidatorsTests(unittest.TestCase):
    def test_worker(self):
        check_validators((ROOT / "infra/release-router/src/worker.js").read_text())

    def test_rejects_unconditional_cache_access(self):
        with self.assertRaisesRegex(AssertionError, "origin preconditions"):
            check_validators('const cache = request.method === "GET" ? caches.default : null')
        with self.assertRaisesRegex(AssertionError, "unchecked warm or cold"):
            check_validators("return await cache.match(request);")

    def test_aliases_detach_immutable_policy(self):
        headers = (ROOT / "infra/releases-pages/_headers").read_text()
        for suffix in (".zip", ".dmg", ".pkg", "-source.tar.gz"):
            alias = headers.split(f"/releases/Aetower{suffix}\n", 1)[1].split("\n\n", 1)[0]
            self.assertEqual(alias.splitlines(), [
                "  ! Cache-Control", "  Cache-Control: public, max-age=120",
            ])
        self.assertIn("Cache-Control: public, max-age=31536000, immutable", headers)
