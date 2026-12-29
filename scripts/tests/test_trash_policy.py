"""One-click Trash must use stricter eligibility than reviewed staging."""
from pathlib import Path
import re
import unittest


SOURCE = (Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageView.swift").read_text()


def body(name, source=SOURCE):
    return source.partition(f"func {name}(")[2].partition("\n    }")[0]


def direct_violations(source):
    for method in ("storageItemPrimaryAction", "storageItemActionMenu", "trashItemDirectly",
                   "storageHomeActionCanMoveToTrash"):
        if not re.search(r"\b(?:if |guard |allSatisfy\()storageItemIsSafeDirectTrash\b", body(method, source)):
            yield method


class TrashPolicyTests(unittest.TestCase):
    def test_direct_and_staging_policy(self):
        self.assertEqual(list(direct_violations(SOURCE)), [])
        self.assertIn("stageable.filter(StorageReclaimPolicy.itemIsSafeDirectTrash)", body("storageHomeActions"))
        self.assertIn("guard storageItemIsTrashActionable(item)", body("stageCleanupItem"))
        for suffix in ("TrashActionable", "SafeDirectTrash"):
            self.assertRegex(body("storageItemIs" + suffix),
                             rf"StorageReclaimPolicy\.itemIs{suffix}\(item\)\s*&& trashPathAvailable\(item.path\)")
        self.assertRegex(body("trashPathAvailable"),
                         r"storageCleanupPathExists\(path\)\s*&& storagePrivilegedCleanupBlocker\(for: path\) == nil")

    def test_rejects_weaker_single_row_guard(self):
        sample = 'func trashItemDirectly(_ item: Item) { guard storageItemIsTrashActionable(item), item.safety == "safe"'
        self.assertIn("trashItemDirectly", direct_violations(sample))
