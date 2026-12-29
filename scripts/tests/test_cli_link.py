"""The CLI can unlink only its verified private copy of a PATH symlink."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-cli/src/install.rs"


def check(source):
    code = re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))
    if re.search(r"remove_file\(|remove_dir_all\(|rename(?:at)?\(|ln-sf", code):
        raise AssertionError("never overwrite or directly remove a PATH entry")
    unlinks = re.findall(r"unlinkat\(([^;]+?)\)(?:[.;?])", code)
    if sorted(unlinks) != sorted((
        "&self.private,LINK_NAME,AtFlags::empty()",
        "self.parent,&self.name,AtFlags::REMOVEDIR",
    )):
        raise AssertionError("unlink only the staged entry and its empty private directory")
    moves = re.findall(r"renameat_with\(([^)]+)\)", code)
    if len(moves) != 2 or not all("RenameFlags::NOREPLACE" in args for args in moves):
        raise AssertionError("claim and restore must both refuse replacement")
    for token in ("parent.lock()", "symlinkat(", "Mode::RWXU", "AtFlags::SYMLINK_NOFOLLOW",
                  "readlinkat(", ".st_dev==", ".st_ino==", ".target==", "actual.matches(expected)"):
        if token not in code:
            raise AssertionError(f"missing ownership guard: {token}")


class CliLinkTests(unittest.TestCase):
    def test_cli_link(self):
        source = SOURCE.read_text()
        check(source)
        with self.assertRaisesRegex(AssertionError, "missing ownership guard"):
            check(source.replace("actual.matches(expected)", "true"))

    def test_rejects_unsafe_operations(self):
        for operation in ("remove_file(link)", "remove_dir_all(stage)", "rename(tmp, link)",
                          "sudo ln -sf new old"):
            with self.subTest(operation=operation), self.assertRaisesRegex(AssertionError, "never overwrite"):
                check(operation)
        with self.assertRaisesRegex(AssertionError, "only the staged"):
            check("unlinkat(parent, LINK_NAME, AtFlags::empty());")
        with self.assertRaisesRegex(AssertionError, "both refuse replacement"):
            check("""
                unlinkat(&self.private, LINK_NAME, AtFlags::empty());
                unlinkat(self.parent, &self.name, AtFlags::REMOVEDIR);
                renameat_with(parent, link, dir, link, RenameFlags::NOREPLACE);
                renameat_with(dir, link, parent, link, RenameFlags::empty());
            """)
