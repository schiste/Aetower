"""Require typed decoding of the Chau7 response, including the correlation ID."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
DYNAMIC = re.compile(r'JSONSerialization\s*\.\s*jsonObject|\[\s*"(?:id|isError|launched|enter_count)"\s*\]\s+as\?|\bInt\(id\)')


class Chau7ResponseTests(unittest.TestCase):
    def test_receive_path(self):
        for path in UI.glob("Chau7*.swift"):
            with self.subTest(path=path):
                self.assertIsNone(DYNAMIC.search(path.read_text()), "Decode Chau7 replies before use")

    def test_rejects_lossy_ids_and_untyped_counts(self):
        for sample in ['object["id"] as? Int', "Int(id)", 'payload["launched"] as? Int']:
            self.assertRegex(sample, DYNAMIC)
        self.assertNotRegex("try JSONSerialization.data(withJSONObject: request)", DYNAMIC)
