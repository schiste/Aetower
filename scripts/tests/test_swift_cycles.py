"""Screen Swift files for cycles through module-visible top-level types."""
from graphlib import CycleError, TopologicalSorter
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
TRIVIA = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:[^"\\\n]|\\.)*"')
DECLARATION = re.compile(
    r"^(?:(?:public|open|internal|final|indirect|nonisolated|@\w+)[ \t]+)*"
    r"(?:struct|enum|class|protocol|actor|typealias)[ \t]+(\w+)", re.M
)


def check_cycles(sources):
    # SwiftPM sees a single target. Approximate its file dependencies by
    # resolving visible type names, excluding nested and file-private types.
    code = {path: TRIVIA.sub(" ", source) for path, source in sources.items()}
    owners = {name: path for path, text in code.items() for name in DECLARATION.findall(text)}
    graph = {}
    for path, text in code.items():
        references = set(re.findall(r"\b[A-Z]\w*\b", text))
        graph[path] = sorted({owners[name] for name in references & owners.keys()} - {path})
    TopologicalSorter(graph).prepare()


class SwiftCycleTests(unittest.TestCase):
    def test_ui_dependencies(self):
        layers = ("Chau7", "Monitor", "AppState", "RepositorySummary", "Snapshot", "FullSnapshot")
        files = sorted(path for path in UI.rglob("*.swift") if path.name.startswith(layers))
        try:
            check_cycles({str(path.relative_to(UI)): path.read_text() for path in files})
        except CycleError as error:
            self.fail("Cyclic Swift dependency: " + " → ".join(reversed(error.args[1])))

    def test_indirect_cycle(self):
        files = {
            "A.swift": "struct Request { let reply: Reply }",
            "B.swift": "public struct Reply { let sink: any Sink }",
            "C.swift": "@MainActor protocol Sink { func send(_ input: Request) }",
        }
        with self.assertRaises(CycleError):
            check_cycles(files)
        files["C.swift"] = 'protocol Sink {} // Request\nlet title = "Reply"'
        check_cycles(files)
