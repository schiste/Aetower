"""Screen destructive Keychain replacement and ignored credential mutations."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
IGNORED = re.compile(r"(?m)^[ \t]*(?:_\s*=\s*)?(?:secrets\.(?:store|delete)|SecItem(?:Add|Delete|Update))\(")


class CredentialFailureTests(unittest.TestCase):
    def test_keychain_updates_existing_item(self):
        helper = (UI / "KeychainHelper.swift").read_text()
        write = helper.split("func store(", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("SecItemDelete(", write)
        self.assertRegex(write, r"(?s)SecItemUpdate\(.*errSecItemNotFound.*SecItemAdd\(")

    def test_mutation_results_are_checked(self):
        for name in ("KeychainHelper.swift", "ProviderAuthModels.swift"):
            source = (UI / name).read_text()
            lines = [1 + source.count("\n", 0, m.start()) for m in IGNORED.finditer(source)]
            self.assertFalse(lines, f"{name}:{lines}: handle credential mutation failures")

    def test_ignored_result(self):
        for call in ("secrets.store(key)", "_ = secrets.delete(account: id)", "SecItemDelete(query)"):
            self.assertRegex(call, IGNORED)
        self.assertNotRegex("guard secrets.delete(account: id) else { return false }", IGNORED)
