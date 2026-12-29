"""Every CLI variant and public renderer needs an executable contract case."""
from pathlib import Path
import re
import unittest


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-cli/src"


def uncovered(command, verbs, tests):
    variants = re.findall(r"^    ([A-Z]\w*)\s*[{,]", command.partition("enum Command {")[2].partition("\n}")[0], re.M)
    renderers = re.findall(r"^pub fn (\w+)\(", verbs, re.M)
    if not variants or not renderers:
        raise AssertionError("CLI coverage inputs are empty")
    for variant in variants:
        if f'"{variant.lower()}"' not in tests:
            yield f"missing parse case for {variant}"
    for renderer in renderers:
        if not re.search(rf"\b{renderer}\(", tests):
            yield f"missing rendering case for {renderer}"


class CliContractTests(unittest.TestCase):
    def test_commands_and_renderers(self):
        tests = "\n".join(p.read_text() for p in (SRC / "tests").glob("*.rs"))
        if (SRC / "tests.rs").exists():
            tests += (SRC / "tests.rs").read_text()
        gaps = list(uncovered((SRC / "main.rs").read_text(), (SRC / "verbs.rs").read_text(), tests))
        self.assertFalse(gaps, gaps)
        self.assertIn("Cli::command().debug_assert()", tests)

    def test_new_command_and_renderer(self):
        missing = uncovered("enum Command {\n    Alert,\n}", "pub fn alert() {}", "")
        self.assertEqual(list(missing), ["missing parse case for Alert", "missing rendering case for alert"])


    def test_limit_and_failed_query_are_forwarded(self):
        main = (SRC / "main.rs").read_text()
        top = main.partition("Command::Top { limit } =>")[2].partition("Command::Findings")[0]
        with self.subTest("top"):
            self.assertRegex(top, r'"top_entities",\s*Value::from\(limit\.clamp\(1, 50\)\)')
        doctor = main.partition("fn run_doctor(")[2].partition("fn run_tools(")[0]
        with self.subTest("doctor"):
            self.assertIn("aetower_diagnostics_overview", doctor)
            self.assertNotRegex(doctor, r"\.(unwrap_or|ok)\(")
            self.assertIn("diagnostics_failed ||", doctor)
