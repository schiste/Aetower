"""Protect homepage, rendered docs, responsive images and release streaming."""
from pathlib import Path
import random
import re
import runpy
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
IMAGES = runpy.run_path(str(ROOT / "scripts/prepare-site-images.py"))
PAGES = runpy.run_path(str(ROOT / "scripts/build-site-pages.py"))
WHOLE_BODY = re.compile(
    r"""(?:\.\s*|\[\s*["'])(?:arrayBuffer|blob|bytes|formData|json|text)(?:["']\s*\])?\s*(?:\?\.\s*)?\("""
)


class SiteBudgetTests(unittest.TestCase):
    def test_release_worker_streams_bodies(self):
        worker = (ROOT / "infra/release-router/src/worker.js").read_text()
        self.assertNotRegex(worker, WHOLE_BODY, "Keep release responses streaming")

    def test_reject_whole_body_reads(self):
        for method in ("arrayBuffer", "blob", "bytes", "formData", "json", "text"):
            with self.subTest(method=method):
                self.assertRegex(f"await response.clone().{method}()", WHOLE_BODY)
                self.assertRegex(f"await cached['{method}']()", WHOLE_BODY)
        self.assertNotRegex("return new Response(response.body, options)", WHOLE_BODY)

    def test_entry_budget(self):
        site = ROOT / "site"
        home = (site / "index.html").read_text()
        for route, page in [("/", home), *PAGES["iter_pages"]()]:
            with self.subTest(route=route):
                deployed = IMAGES["web_markup"](page)
                shots = IMAGES["check_page"](route, deployed)
                self.assertEqual(deployed.count(IMAGES["ICON"]), 2)
                for src, height in shots.items():
                    IMAGES["check_png"](site / src[1:], (1600, height), 450 * 1024)
        for image in (site / "assets").glob("*.png"):
            with self.subTest(asset=image.name):
                self.assertLessEqual(image.stat().st_size, 450 * 1024)

    def test_reject_script_and_unoptimized_images(self):
        for snippet, message in [
            ('<script src="/big.js"></script>', "Executable scripts"),
            ('<img src="/assets/aetower-app-icon-preview.png">', "small wordmark"),
            ('<img src="/assets/aetower-x.png">', "Load screenshot lazily"),
            ('<img src="/assets/aetower-x.png" loading="lazy" decoding="async">', "responsive"),
        ]:
            with self.subTest(fragment=snippet), self.assertRaisesRegex(ValueError, message):
                IMAGES["check_page"]("/docs/", snippet)

    def test_compressed_limits(self):
        body = random.Random(1).randbytes(64 * 1024).hex()
        IMAGES["check_page"]("/docs/", body[:32000])
        for route, page in [("/", body[:32000]), ("/docs/", body)]:
            with self.assertRaisesRegex(ValueError, "exceeds gzip budget"):
                IMAGES["check_page"](route, page)

    def test_missing_oversized_and_wrong_dimension_pngs(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "icon.png"
            for content in [None, bytes(65537), b"invalid"]:
                if content is not None:
                    path.write_bytes(content)
                with self.assertRaises(ValueError):
                    IMAGES["check_png"](path, (96, 96), 64 * 1024)
