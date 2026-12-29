"""Provider views must distinguish local removal from remote revocation."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
IGNORED = re.compile(
    r"\.clearOAuthCredential\s*\(|try\?\s*(?:await\s+)?[\w.]*\.revoke\s*\("
    r'|^[ \t]*(?:_\s*=\s*)?[\w.()]+\.storeManualToken\s*\(\s*""', re.M
)


class DisconnectFailureTests(unittest.TestCase):
    def test_disconnect_results(self):
        for path in UI.rglob("*View.swift"):
            source = path.read_text()
            lines = [1 + source.count("\n", 0, m.start()) for m in IGNORED.finditer(source)]
            with self.subTest(path=path):
                self.assertFalse(lines, f"{path.name}:{lines}: report local and remote removal failures")

    def test_ignored_disconnect(self):
        for text in ("store.clearOAuthCredential(for: provider)", "_ = try? await client.revoke(",
                     'credentials.storeManualToken("", for: provider)'):
            self.assertRegex(text, IGNORED)
        self.assertNotRegex("_ = try store.removeOAuthCredential(for: provider)", IGNORED)
