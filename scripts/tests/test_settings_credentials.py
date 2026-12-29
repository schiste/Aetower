"""Keep credential routing in the account adapter, outside the settings view."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
CONCRETE = re.compile(r"\b(?:KeychainHelper|SecItem(?:Add|Delete|Update|CopyMatching))\b")


class SettingsCredentialsTests(unittest.TestCase):
    def test_views_do_not_route_credentials(self):
        for path in UI.rglob("*View.swift"):
            source = path.read_text()
            lines = [1 + source.count("\n", 0, m.start()) for m in CONCRETE.finditer(source)]
            self.assertFalse(lines, f"{path.name}:{lines} move credential selection to an adapter")

    def test_fixed_accounts_and_security_calls(self):
        for expr in ("KeychainHelper.store(token, account: name)", "SecItemDelete(params)"):
            self.assertRegex(expr, CONCRETE)
        self.assertNotRegex("credentials.store(value)", CONCRETE)
