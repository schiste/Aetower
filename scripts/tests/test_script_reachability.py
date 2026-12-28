"""Screen Python build tools for unused imports and loop variables."""
import ast
from pathlib import Path
import unittest


def unused_names(source):
    tree = ast.parse(source)
    loads = {node.id for node in ast.walk(tree)
             if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Load)}
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module == "__future__":
            continue
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            for alias in node.names:
                name = alias.asname or alias.name.split(".")[0]
                if name != "*" and name not in loads:
                    yield alias.lineno, name
        elif isinstance(node, (ast.For, ast.AsyncFor)):
            for target in ast.walk(node.target):
                if (isinstance(target, ast.Name) and isinstance(target.ctx, ast.Store)
                        and not target.id.startswith("_") and target.id not in loads):
                    yield target.lineno, target.id


class ScriptReachabilityTests(unittest.TestCase):
    def test_build_scripts(self):
        issues = [
            f"{path.name}:{line}: unused {name}"
            for path in sorted(Path(__file__).resolve().parents[1].glob("*.py"))
            for line, name in unused_names(path.read_text())
        ]
        self.assertFalse(issues, "\n".join(issues))

    def test_aliases_and_discarded_indices(self):
        source = """from __future__ import annotations
import os.path
from pathlib import Path as File
import sys  # sys
for index, value in enumerate(files):
    print(File(os.path.basename(value)), "index")
for _, value in enumerate(files):
    print(value)
"""
        self.assertEqual(list(unused_names(source)), [(4, "sys"), (5, "index")])
