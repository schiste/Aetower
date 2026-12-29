"""Keep private release values out of progress and failure messages."""
from pathlib import Path
import re
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
SENSITIVE = re.compile(
    r"\$\{?(?:AETOWER_SIGN_IDENTITY|detected_identity|AETOWER_APPCAST_URL|"
    r"TAP_REPO_URL|REMOTE_URL)\b"
)


def unsafe_logs(source):
    for command in re.finditer(r"^[ \t]*(?:echo|printf)[ \t]+(?:.*\\\n)*.*", source, re.M):
        if SENSITIVE.search(command[0]):
            yield source.count("\n", 0, command.start()) + 1


class ReleaseLoggingTests(unittest.TestCase):
    def test_release_diagnostics(self):
        issues = [
            f"{name}:{line}: release diagnostic exposes an identity or URL"
            for name in ("publish-homebrew-tap.sh", "release-candidate.sh",
                         "release.sh", "release-public-preview.sh")
            for line in unsafe_logs((SCRIPTS / name).read_text())
        ]
        self.assertFalse(issues, "\n".join(issues))

    def test_diagnostics_only(self):
        self.assertEqual(list(unsafe_logs('echo "$REMOTE_URL" >&2')), [1])
        self.assertEqual(list(unsafe_logs('printf "%s" \\\n "${AETOWER_APPCAST_URL:-}"')), [1])
        self.assertEqual(list(unsafe_logs('git clone "$TAP_REPO_URL" "$TAP_DIR"')), [])
