"""Use the exact trusted local configuration checked by each wrapper."""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
HELPER = SCRIPTS / "release-environment.sh"
CALLERS = (
    "release-public-preview", "release-candidate", "generate-source-archive",
    "verify-public-preview", "publish-homebrew-tap", "verify-published-release", "package-macos",
)


def shared(source):
    return ('load_release_environment "$@"' in source
            and '. "$ROOT/scripts/release-environment.sh"' in source
            and not re.search(r'^\s*\.\s+"\$ENV_FILE"', source, re.M))


class ReleaseEnvironmentTests(unittest.TestCase):
    def test_owner(self):
        for caller in CALLERS:
            with self.subTest(caller=caller):
                self.assertTrue(shared((SCRIPTS / f"{caller}.sh").read_text()))
        self.assertFalse(shared('set -a\n. "$ENV_FILE"\nset +a'))

    def test_checked_path_and_shell_options(self):
        with tempfile.TemporaryDirectory(prefix="release env ") as directory:
            root = Path(directory)
            shadow = root / "commands"
            shadow.mkdir()
            (shadow / "fixture.env").write_text("EXPORTED=wrong\n")
            (root / "fixture.env").write_text('EXPORTED="local $1"\n')
            for name in ("fixture.env", str(root / "fixture.env"), "./fixture.env", "absent.env"):
                for option in ("-eu", "-aeu"):
                    with self.subTest(name=name, option=option):
                        result = subprocess.run(
                            ["sh", option, "-c", """
                            . "$HELPER"
                            before=$-
                            load_release_environment "$@"
                            test "$before" = "$-"
                            sh -c 'printf "%s" "\x24{EXPORTED:-missing}"'
                            """, "loader", "argument"],
                            cwd=root, env={"PATH": f"{shadow}:/bin:/usr/bin", "HELPER": str(HELPER),
                                           "ROOT": str(root), "AETOWER_RELEASE_ENV_FILE": name},
                            check=True, capture_output=True, text=True, timeout=3,
                        )
                        self.assertEqual(result.stdout, "missing" if name == "absent.env" else "local argument")
