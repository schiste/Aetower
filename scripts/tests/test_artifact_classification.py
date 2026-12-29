"""Protect first-match precedence independently of the cleanup safety policy."""
from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def function(source, name, budget):
    match = re.search(rf"^( *)(?:pub\(super\) )?fn {name}\(.*?^\1}}", source, re.M | re.S)
    if not match:
        raise AssertionError(f"missing classifier stage {name}")
    body = match.group()
    if len(body.splitlines()) > budget:
        raise AssertionError(f"{name} must stay within {budget} lines")
    return body


def ordered(source, *markers):
    source = re.sub(r"\s+\.", ".", source)
    cursor = 0
    for marker in markers:
        index = source.find(marker, cursor)
        if index < 0:
            raise AssertionError(f"missing or out-of-order classification clause: {marker}")
        cursor = index + len(marker)


def check_classification(cleanup, stages):
    entry = function(cleanup, "classify_artifact", 15)
    ordered(entry, "plugin_taxonomy_rule(", ".or_else(|| classification::builtin(")
    dispatch = function(stages, "builtin", 40)
    ordered(dispatch, "facts.sensitive_storage()", "metadata.is_file()", "facts.regular_file()",
            "!metadata.is_dir()", "return None", "facts.developer_directory()",
            ".or_else(|| facts.package_cache())", ".or_else(|| facts.app_data())",
            ".or_else(|| facts.app_cache())", ".or_else(|| facts.named_directory())")
    ordered(function(stages, "regular_file", 20), "self.named_file()", "MIN_ITEM_BYTES",
            "self.media_file()", "self.other_file()")
    ordered(function(stages, "named_file", 65), 'ends_with(".log")', "is_app_preferences_path(",
            "is_app_receipt_path(", "is_launch_item_path(", "is_download_archive_path(",
            "is_release_artifact_file(")
    ordered(function(stages, "other_file", 55), "file_access_age_days(", "is_colima_vm_path(",
            "LARGE_FILE_BYTES", "is_similarity_binary_path(")


class ArtifactClassification(unittest.TestCase):
    def test_classifier_delegates_in_order(self):
        source = STORAGE / "cleanup/classification.rs"
        check_classification((STORAGE / "cleanup.rs").read_text(),
                             source.read_text() if source.exists() else "")

    def test_rejects_oversized_classifiers(self):
        with self.assertRaisesRegex(AssertionError, "within 15 lines"):
            function("fn classify_artifact() {\n" + "    check();\n" * 20 + "}", "classify_artifact", 15)

    def test_swapping_real_clauses_is_rejected(self):
        source = (STORAGE / "cleanup/classification.rs").read_text()
        swaps = {"facts.app_data()": "facts.app_cache()", "facts.app_cache()": "facts.app_data()"}
        swapped = re.sub(r"facts\.app_(?:cache|data)\(\)", lambda match: swaps[match.group()], source)
        with self.assertRaisesRegex(AssertionError, "out-of-order"):
            check_classification((STORAGE / "cleanup.rs").read_text(), swapped)
