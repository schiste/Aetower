"""Documentation metadata and rendering share one source snapshot."""
from collections import Counter
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


SITE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "build-site-pages.py"))


class SiteDocumentReadTests(unittest.TestCase):
    def test_one_read_per_document(self):
        docs = list(SITE["DOCS"].glob("*.md"))
        self.assertTrue(docs)
        reads = Counter()
        read = Path.read_text

        def counted(path, *args, **kwargs):
            if path.suffix == ".md":
                reads[path] += 1
            return read(path, *args, **kwargs)

        with patch.object(Path, "read_text", counted):
            pages = dict(SITE["iter_pages"]())
        static = [SITE["ROOT"] / name for name in ("CHANGELOG.md", "PRIVACY.md", "SECURITY.md")]
        self.assertEqual(reads, Counter([*docs, *static, SITE["SITE"] / "pages" / "cli.md"]))
        for doc in docs:
            self.assertIn(SITE["doc_url"](doc.stem), pages)
