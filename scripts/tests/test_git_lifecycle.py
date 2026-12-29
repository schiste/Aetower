"""Git inventory probes must leave pipe ownership to reports::command."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/repo.rs"
RAW_PROCESS = re.compile(r"(?:\bStdio\s*::\s*piped|\.\s*(?:spawn|output|status|try_wait|wait_with_output))\s*\(")


def check_git_lifecycle(source):
    lines = [1 + source.count("\n", 0, match.start()) for match in RAW_PROCESS.finditer(source)]
    if lines:
        raise AssertionError(f"repo.rs:{lines} use reports::command::capture for Git pipes and process cleanup")


def check_isolation(source, fixtures):
    helper = source.partition("fn git_command(")[2].split("\n}", 1)[0]
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
                "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG_COUNT"):
        if f'"{key}"' not in helper or ".env_remove(" not in helper:
            raise AssertionError(f"Git subprocess inherits {key}")
    if 'Command::new("git")' in fixtures or "repo::fixture_git_command(" not in fixtures:
        raise AssertionError("fixture bypasses isolated Git command")


class GitLifecycleTests(unittest.TestCase):
    def test_repository_isolation(self):
        source = SOURCE.read_text()
        fixtures = (SOURCE.parent / "tests/mod.rs").read_text()
        check_isolation(source, fixtures)
        with self.assertRaisesRegex(AssertionError, "GIT_INDEX_FILE"):
            check_isolation(source.replace('"GIT_INDEX_FILE"', '""'), fixtures)
        with self.assertRaisesRegex(AssertionError, "bypasses"):
            check_isolation(source, 'Command::new("git")')

    def test_source(self):
        check_git_lifecycle(SOURCE.read_text())

    def test_rejects_raw_processes(self):
        for expression in ("Stdio::piped()", "git\n .spawn()", "git.output()", "git.status()",
                           "child.try_wait()", "child.wait_with_output()"):
            with self.subTest(expression=expression), self.assertRaisesRegex(AssertionError, "capture"):
                check_git_lifecycle(expression)

    def test_accepts_bounded_capture(self):
        check_git_lifecycle('let output = capture(Command::new("git"), None, timeout)?;')
