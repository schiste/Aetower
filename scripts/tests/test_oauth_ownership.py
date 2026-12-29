"""Screen cross-window OAuth callbacks and credential commits."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_connector(source):
    for action in re.finditer(r"\.(?:storeOAuthCredential|removeOAuthCredential)\(", source):
        prefix = source[:action.start()].rsplit("func ", 1)[-1].rsplit("await ", 1)[-1]
        if not re.search(r"guard authority\.recordMutation\(attempt\)", prefix):
            raise AssertionError("Recheck shared ownership before mutating provider credentials")
    if "authority.claim(" not in source or "authority.release(" not in source:
        raise AssertionError("Claim and release the provider lease in every connector")


class OAuthOwnershipTests(unittest.TestCase):
    def test_connector_ownership(self):
        for name in ("GitHub", "Cloudflare"):
            with self.subTest(provider=name):
                check_connector((UI / f"{name}OAuthConnectorView.swift").read_text())

    def test_local_or_early_guard_is_insufficient(self):
        for check in ("phase.owns(attempt)", "authority.recordMutation(attempt)"):
            with self.assertRaisesRegex(AssertionError, "Recheck"):
                check_connector(f"guard {check} else {{ return }}\nawait read()\nstore.storeOAuthCredential(data)")
