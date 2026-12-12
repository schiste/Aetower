"""Keep the engine independent of ambient process configuration."""
from pathlib import Path
import re
import unittest


ENV_READ = re.compile(r"\benv\s*::\s*(?:\{\s*)?(?:var|var_os|vars|vars_os)\b")


class CoreConfigTests(unittest.TestCase):
    def test_environment_boundary(self):
        src = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
        for path in src.rglob("*.rs"):
            if path != src / "config.rs":
                with self.subTest(path=path):
                    self.assertIsNone(ENV_READ.search(path.read_text()), "Read settings in config.rs")

    def test_detects_ambient_configuration(self):
        for text in ('std::env::var("EXAMPLE")', 'env::var_os("EXAMPLE")', "use std::env::vars;"):
            self.assertRegex(text, ENV_READ)
        self.assertNotRegex("std::env::temp_dir()", ENV_READ)
