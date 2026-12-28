"""Regression controls for the homepage and generated-page CSS gate."""
from pathlib import Path
import runpy
import tempfile
import unittest


CHECK = runpy.run_path(str(Path(__file__).parents[1] / "check-ui-reachability.py"))


class SiteReachabilityTests(unittest.TestCase):
    def test_isolated_stylesheets_and_generated_classes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            (root / "site/templates").mkdir(parents=True)
            (root / "site/assets").mkdir()
            (root / "site/index.html").write_text(
                '<style>.home, .generated { color: red }</style><div class="home"></div>'
            )
            (root / "site/templates/shell.html").write_text(
                '<style>.generated, .home { color: red }</style>'
            )
            (root / "scripts/build-site-pages.py").write_text(
                """def iter_pages():
    yield "/docs/", "<p class='generated'>Docs</p>"
"""
            )
            errors = list(CHECK["site_issues"](root))
            self.assertEqual(errors, [
                f"{root}/site/index.html:1: unused selector .generated",
                f"{root}/site/templates/shell.html:1: unused selector .home",
            ])

    def test_child_and_descendant_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "shell.html"
            source.write_text("""<style>
                @media (max-width: 430px) {
                    .copy > p .mono,
                    .copy li .mono:hover,
                    .copy > p { color: blue }
                }
                </style>""")
            documents = [
                '<div class="copy"><p>Text</p><ul><li><b class="mono">1</b></li></ul></div>',
                '<p><i class="mono">2</i></p>',
                '<div class="copy"><div><p><i class="mono">3</i></p></div></div>',
            ]
            self.assertEqual(list(CHECK["stylesheet_issues"](source, documents)), [
                f"{source}:3: unused selector .copy > p .mono",
            ])

    def test_comments_and_fallback_values(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "index.html"
            source.write_text("""<style>
                /* .unused { color: var(--dead) } */
                :root { --dead: red; --used: green; --inline: purple }
                p { color: var(--used, black) }
                </style>""")
            documents = ['<p style="color: var(--inline)">var(--dead)</p>']
            self.assertEqual(list(CHECK["stylesheet_issues"](source, documents)), [
                f"{source}:3: unused custom property --dead",
            ])
