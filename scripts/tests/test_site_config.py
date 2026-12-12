from pathlib import Path
import runpy
import tempfile
import unittest

CHECK = runpy.run_path(str(Path(__file__).parents[1] / "check-site-config.py"))["check"]


class SiteConfigurationTests(unittest.TestCase):
    def test_public_sources(self):
        CHECK(Path(__file__).parents[2] / "site")

    def test_documentation_is_not_client_code(self):
        with tempfile.TemporaryDirectory() as root:
            page = Path(root) / "index.html"
            page.write_text("<code>process.env.EXAMPLE</code>")
            CHECK(Path(root))
            for expression in ("import.meta.env.EXAMPLE", "process.env.EXAMPLE", "SERVER_ONLY_EXAMPLE"):
                page.write_text(f"<script>const setting = {expression}</script>")
                with self.assertRaises(SystemExit):
                    CHECK(Path(root))
