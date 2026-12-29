from pathlib import Path
import re
import runpy
import subprocess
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

    def test_deployed_outputs(self):
        examples = [
            ("index.html", '<meta name="config" content="SERVER_ONLY_EXAMPLE">'),
            ("index.html", '<div onclick="process&#46;env.EXAMPLE"></div>'),
            ("index.html", '<script>process["env"].EXAMPLE</script>'),
            ("index.html", '<style>body{background:url(PRIVATE_ENV_EXAMPLE)}</style>'),
            ("index.html", '<p>AETOWER_PRIVATE_EXAMPLE</p>'),
            ("index.htm", '<!-- AETOWER_PRIVATE_EXAMPLE -->'),
            ("index.html", '<code onclick="process.env.EXAMPLE">example</code>'),
            ("index.html", '<script>window.VITE_PRIVATE_EXAMPLE</script>'),
            ("index.html", '<script>window.NEXT_PUBLIC_CLIENT_SECRET</script>'),
            ("bundle.mjs", "import.meta['env'].EXAMPLE"),
            ("bundle.js.map", '{"sourcesContent":["SERVER_ONLY_EXAMPLE"]}'),
            ("site.css", "body{background:url(PRIVATE_ENV_EXAMPLE)}"),
            (".env.production", "EXAMPLE=fixture"),
            (".dev.vars.preview", "EXAMPLE=fixture"),
        ]
        for name, content in examples:
            with self.subTest(asset=name), tempfile.TemporaryDirectory() as root:
                path = Path(root) / name
                path.write_text(content + "\n<!-- fixture-value -->")
                with self.assertRaises(SystemExit) as failure:
                    CHECK(Path(root))
                self.assertNotIn("fixture-value", str(failure.exception))

    def test_public_metadata_and_inert_examples(self):
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "index.html").write_text(
                '<meta content="NEXT_PUBLIC_SITE_URL"><code>VITE_PRIVATE_EXAMPLE</code>'
                '<pre>process["env"].EXAMPLE</pre><script>window.VITE_VERSION</script>'
            )
            CHECK(Path(root))

    def test_public_release_router(self):
        subprocess.run(["node", str(Path(__file__).with_name("test_release_router.mjs"))],
                       check=True, timeout=10)

    def test_worker_failure_boundaries(self):
        source = (Path(__file__).parents[2] / "infra/release-router/src/worker.js").read_text()
        silent = re.compile(r"(?:\bcatch\s*(?:\([^)]*\))?|\.catch\(\s*\([^)]*\)\s*=>)\s*\{\s*\}")
        for sample in ("catch {}", "catch (err) { }", "pending.catch(() => {})"):
            self.assertRegex(sample, silent)
        self.assertNotRegex(source, silent)
        for match in re.finditer(r"\b(?:fetch|cache\.(?:put|match))\(", source):
            prefix = source[:match.start()].rsplit("\n", 1)[-1].strip()
            if prefix.startswith("//") or prefix == "async":
                continue
            self.assertRegex(prefix, r"\bawait$", "inspect every router promise")
        for body in re.findall(r"\bcatch\s*(?:\([^)]*\))?\s*\{([^}]*)", source):
            self.assertRegex(body, r"\breportFailure\(", "diagnose failures without request details")
