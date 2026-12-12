"""Protect the static landing page and lazy-loaded screenshots."""
import gzip
from html.parser import HTMLParser
from pathlib import Path
import unittest


class EntryParser(HTMLParser):
    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "script" and ("src" in values or values.get("type") != "application/ld+json"):
            raise AssertionError("Executable scripts need an explicit entry budget")
        if tag == "img" and values.get("src", "").startswith("/assets/aetower-"):
            if not values["src"].endswith("app-icon-preview.png") and values.get("loading") != "lazy":
                raise AssertionError(f"Load screenshot lazily: {values['src']}")


class SiteBudgetTests(unittest.TestCase):
    def test_entry_budget(self):
        site = Path(__file__).resolve().parents[2] / "site"
        entry = (site / "index.html").read_bytes()
        self.assertLessEqual(len(gzip.compress(entry, compresslevel=9)), 12 * 1024)
        EntryParser().feed(entry.decode())
        for image in (site / "assets").glob("*.png"):
            with self.subTest(asset=image.name):
                self.assertLessEqual(image.stat().st_size, 450 * 1024)
