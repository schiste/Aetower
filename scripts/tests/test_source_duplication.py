import json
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

    def test_pinned_portable_runner(self):
        root = Path(__file__).resolve().parents[2]
        workflow = (root / ".github/workflows/clones.yml").read_text()
        for required in ("runs-on: ubuntu-24.04", "npm ci --ignore-scripts",
                         "scripts/check-source-duplication.py", 'scripts/check-clones.sh "$BASE"',
                         "github.event.pull_request.base.sha", "fetch-depth: 0"):
            self.assertIn(required, workflow)
        tool = root / "tools/duplication"
        version = json.loads((tool / "package.json").read_text())["dependencies"]["jscpd"]
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        packages = json.loads((tool / "package-lock.json").read_text())["packages"]
        self.assertEqual(packages["node_modules/jscpd"]["version"], version)
        self.assertIn("node_modules/jscpd-linux-x64-gnu", packages)
        for path, details in packages.items():
            if path:
                self.assertTrue(details["resolved"].startswith("https://registry.npmjs.org/"))
                self.assertTrue(details["integrity"].startswith("sha512-"))
