"""Regression cases for features on the shipping dependency graph."""
from pathlib import Path
import runpy
import tempfile
import unittest


issues = runpy.run_path(str(Path(__file__).parents[1] / "check-runtime-features.py"))["issues"]


class RuntimeFeatureTests(unittest.TestCase):
    def check(self, shared, member):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "app").mkdir()
            (root / "Cargo.toml").write_text(
                '[workspace]\nmembers = ["app"]\n[workspace.dependencies]\n' + shared
            )
            (root / "app/Cargo.toml").write_text('[package]\nname = "app"\n' + member)
            return [message.split(": ", 1)[1] for message in issues(root)]

    def test_inherited_features_and_target_aliases(self):
        shared = 'info = { package="sysinfo", version="0.38", default-features=false, features=["system"] }'
        target = "[target.'cfg(unix)'.dependencies]\n"
        self.assertEqual(self.check(shared, target + 'info.workspace=true'), [])
        member = target + 'info = { workspace=true, features=["disk"] }'
        self.assertEqual(self.check(shared, member), ["unexpected runtime feature sysinfo/disk"])

    def test_defaults_and_dev_dependencies(self):
        self.assertEqual(self.check('sysinfo="0.38"', '[dependencies]\nsysinfo.workspace=true'),
                         ["disable default sysinfo features"])
        self.assertEqual(self.check('', '[dev-dependencies]\nsysinfo="0.38"'), [])
        self.assertEqual(self.check('', '[dependencies]\ninfo={package="sysinfo",version="0.38"}'),
                         ["disable default sysinfo features"])
