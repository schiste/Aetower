"""Screen the website deployment for serial or duplicate HEAD probes."""

from pathlib import Path
import re
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


def check_deploy(code):
    if "check-deployed-website.py" not in code or re.search(r"\bcurl\b", code):
        raise AssertionError("delegate smoke checks to the bounded HEAD runner")


def check_runner(code):
    if not re.search(r"^MAX_HEADS = [2-4]$", code, re.M) or "start + MAX_HEADS" not in code:
        raise AssertionError("limit each batch to four HEAD requests")
    if code.count("releases/appcast.xml") != 1 or code.count("headers=True") != 1:
        raise AssertionError("read status and router marker from one appcast response")


class WebsiteCheckBudgetTests(unittest.TestCase):
    def test_deploy(self):
        check_deploy((SCRIPTS / "deploy-website.sh").read_text())

    def test_runner(self):
        path = SCRIPTS / "check-deployed-website.py"
        self.assertTrue(path.is_file(), "missing bounded HEAD runner")
        check_runner(path.read_text())

    def test_rejects_serial_and_duplicate_requests(self):
        with self.assertRaisesRegex(AssertionError, "bounded HEAD"):
            check_deploy('for path in docs privacy; do curl -I "$path"; done')
        with self.assertRaisesRegex(AssertionError, "one appcast"):
            check_runner('MAX_HEADS = 4\nbatch = pages[start:start + MAX_HEADS]\n'
                         'head("releases/appcast.xml")\nhead("releases/appcast.xml", headers=True)')
