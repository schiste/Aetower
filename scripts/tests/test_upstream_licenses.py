"""Check reviewed upstream notices independently of network and build state."""
import hashlib
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]

# Original UTF-8 bytes verified against Git blobs at the locked revisions.
# Strip only trailing horizontal whitespace in the checked-in copies.
REVIEWED = [
    # https://github.com/sparkle-project/Sparkle/blob/eef1a539a373c1f1a320624b1130fc5de7b2e100/LICENSE
    ("third-party/licenses/Sparkle-eef1a539a373c1f1a320624b1130fc5de7b2e100.txt",
     "816be66341dd11b22806862dffd8392b240babaced1cdf24da2ff413ef00c3fd"),
    # https://github.com/mozilla/uniffi-rs/blob/856f77b6fdf78fae45bc3c394499df60f8cc5851/LICENSE
    ("third-party/licenses/uniffi-rs-856f77b6fdf78fae45bc3c394499df60f8cc5851.txt",
     "1f256ecad192880510e84ad60474eab7589218784b9a50bc7ceee34c2b91f1d5"),
    # https://github.com/madsmtm/objc2/blob/7b1abfd750a2cacaea71d6a56ecfb83cb7de560b/LICENSE.md
    ("third-party/licenses/objc2-7b1abfd750a2cacaea71d6a56ecfb83cb7de560b.txt",
     "7f976f7e9cb2d87df7230606feb932c3f21ac0e664045a775b600046ff850c54"),
]


class UpstreamLicenseTests(unittest.TestCase):
    def test_locked_texts(self):
        for name, expected in REVIEWED:
            with self.subTest(name=name):
                self.assertEqual(hashlib.sha256((ROOT / name).read_bytes()).hexdigest(), expected)

    def test_sparkle_revision(self):
        pins = json.loads((ROOT / "macos/Package.resolved").read_text())["pins"]
        self.assertEqual(len(pins), 1)
        self.assertEqual(pins[0]["location"], "https://github.com/sparkle-project/Sparkle")
        self.assertIn(pins[0]["state"]["revision"], REVIEWED[0][0])
