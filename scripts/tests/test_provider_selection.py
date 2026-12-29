"""Provider status identity must honor invalid metadata without touching Keychain."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/ProviderAuthModels.swift"


def check_selection(source):
    def body(name):
        start = source.index(f"func {name}(")
        return re.sub(r"\s+", "", source[start:source.index("\n    }", start)])

    for method in ("credentialSource", "resolvedCredential"):
        code = body(method)
        if "selection(for:" not in code or "case.invalid:" not in code:
            raise AssertionError(f"{method} must distinguish invalid metadata from a legacy credential")
    choice = body("selection")
    if re.search(r"secrets\.|KeychainHelper\.|(?:manualToken|oauthCredential|checked\w*)\(", choice):
        raise AssertionError("evaluating provider status identity must not read secrets")
    if "allMetadata()" not in choice or ".invalid" not in choice:
        raise AssertionError("missing a checked v1 metadata read")


class ProviderSelectionTests(unittest.TestCase):
    def test_source(self):
        check_selection(SOURCE.read_text())

    def test_rejects_unchecked_manual_fallback(self):
        with self.assertRaisesRegex(AssertionError, "legacy credential"):
            check_selection("func credentialSource() { metadata(for: provider).source\n    }")

    def test_rejects_secret_read_on_status_check(self):
        with self.assertRaisesRegex(AssertionError, "read secrets"):
            check_selection("""
    func credentialSource() { switch selection(for: p) { case .invalid: return .none }
    }
    func resolvedCredential() { switch selection(for: p) { case .invalid: return nil }
    }
    func selection() { manualToken(for: p)
    }""")
