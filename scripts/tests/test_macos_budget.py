"""Guard Swift runtime imports and the size of the copied SwiftPM resource kit."""
from pathlib import Path
import re
import unittest


SOURCES = Path(__file__).resolve().parents[2] / "macos/Sources"
UPDATER = Path("AetowerUI/UpdaterController.swift")
RESOURCE_LIMIT = 64 * 1024
IMPORT = re.compile(
    r"(?:^|;)[ \t]*(?:(?:@\w+|public|private|internal|fileprivate|package)\s+)*"
    r"import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"(Sparkle|XCTest|Testing)\b",
    re.M,
)


def check_imports(path, source):
    for match in IMPORT.finditer(source):
        module = match[1]
        if module == "Sparkle" and path == UPDATER:
            continue
        line = source.count("\n", 0, match.start(1)) + 1
        reason = "use UpdaterController" if module == "Sparkle" else "keep test imports in Tests"
        raise AssertionError(f"{path}:{line}: {module} in production code, {reason}")


def check_resources(sizes):
    total = sum(sizes)
    if total > RESOURCE_LIMIT:
        raise AssertionError(f"SwiftPM resource kit exceeds {RESOURCE_LIMIT} bytes ({total} bytes)")


class MacOSBudgetTests(unittest.TestCase):
    def test_production_imports(self):
        for path in sorted(SOURCES.rglob("*.swift")):
            with self.subTest(path=path):
                check_imports(path.relative_to(SOURCES), path.read_text())

    def test_copied_resources(self):
        kit = SOURCES / "AetowerUI/Resources/Aethyme"
        self.assertTrue(kit.is_dir())
        check_resources(path.stat().st_size for path in kit.rglob("*") if path.is_file())

    def test_rejects_restricted_imports(self):
        app = Path("AetowerApp/AetowerApp.swift")
        for statement in ("import Sparkle", "import class Sparkle.SPUUpdater",
                          "@testable import XCTest", "internal import Testing"):
            with self.subTest(statement=statement), self.assertRaisesRegex(AssertionError, "production code"):
                check_imports(app, statement)
        check_imports(UPDATER, "import Sparkle")
        check_imports(app, "// import Sparkle\nimport TestingTools")

    def test_rejects_oversize_kit(self):
        check_resources([RESOURCE_LIMIT])
        with self.assertRaisesRegex(AssertionError, "65537 bytes"):
            check_resources([RESOURCE_LIMIT, 1])
