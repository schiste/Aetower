from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


CHECK = runpy.run_path(str(Path(__file__).parents[1] / "check-source-duplication.py"))


class SourceDuplicationTests(unittest.TestCase):
    def test_strip_rust_test_bodies_only(self):
        source = """fn before() {}
#[cfg(test)]
mod tests {
    fn sample() {
        let it = true;
    }
}
impl Context {
    #[cfg(test)]
    fn helper(&self) {
        return;
    }
    fn retained(&self) {}
}
#[cfg(test)]
mod external;
fn after() {}
"""
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            src, dst = directory / "src", directory / "output"
            (src / "tests").mkdir(parents=True)
            for path in ["lib.rs", "query_tests.rs", "tests/mod.rs"]:
                (src / path).write_text(source)
            CHECK["copy_runtime"](src, dst)
            self.assertEqual(list(dst.rglob("*.rs")), [dst / "lib.rs"])
            runtime = (dst / "lib.rs").read_text()
            for kept in ("fn before", "fn retained", "fn after"):
                self.assertIn(kept, runtime)
            for test in ("fn sample", "fn helper"):
                self.assertNotIn(test, runtime)

    @patch("subprocess.run")
    def test_failure_is_not_masked_by_other_language(self, run):
        run.return_value.returncode = 1
        self.assertEqual(CHECK["check"]("rust", "src"), 1)
        args = run.call_args.args[0]
        self.assertEqual(args[args.index("--min-tokens") + 1], "60")
        self.assertEqual(args[args.index("--threshold") + 1], "2")
