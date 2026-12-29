"""Keep path probes scoped to one repository and serialize Git status commands."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def body(source, name):
    code = source.partition(f"fn {name}")[2].partition("\n}")[0]
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", code))


def check_scope(code):
    if not re.search(r"thread::scope\(.*?\.spawn_scoped\(.*?=local\(\);.*?\.join\(\)", code):
        raise AssertionError("run the local Git read before joining its scoped sibling")


def check_batch(code, root):
    if f"git_path_sets({root},&relative_paths)" not in code or re.search(
        r"git_(?:ignored|tracked)_path_set\(|\.spawn", code
    ):
        raise AssertionError("use one concurrent tracked/ignored batch per repository")


def check_status(annotate):
    if not re.search(
        r"join_git_reads\(\|\|[\w:]*git_path_sets\(.*?\),\|\|git_status_path_map\("
        r"repo_root,&relative_paths\),?\);letrepo_dirty=git_repository_has_active_changes\(repo_root\);",
        annotate,
    ):
        raise AssertionError("overlap path status, then check whole-repository status separately")


class GitOverlapTests(unittest.TestCase):
    def test_scoped_worker(self):
        check_scope(body((STORAGE / "repository_artifacts.rs").read_text(), "join_git_reads"))

    def test_artifacts(self):
        source = (STORAGE / "repository_artifacts.rs").read_text()
        check_batch(body(source, "finalize_repository_artifacts"), "&repository_root")
        self.assertRegex(
            body(source, "git_path_sets"),
            r"join_git_reads\(\|\|git_tracked_path_set\(.*?\),\|\|git_ignored_path_set\(",
        )

    def test_report(self):
        annotate = body((STORAGE / "report.rs").read_text(), "annotate_items_source_control")
        check_batch(annotate, "repo_root")
        check_status(annotate)

    def test_rejects_early_join(self):
        serial = "thread::scope(|s|{letjob=builder.spawn_scoped(s,read);job.join();letanswer=local();})"
        with self.assertRaisesRegex(AssertionError, "before joining"):
            check_scope(serial)
