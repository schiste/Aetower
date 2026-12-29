"""Validate Aetower's literal SwiftPM target declarations and internal imports."""
from graphlib import TopologicalSorter
from pathlib import Path
import re


ALLOWED = {
    "aetower_ffiFFI": set(),
    "AetowerBindings": {"aetower_ffiFFI"},
    "AetowerBridge": {"AetowerBindings"},
    "AetowerUI": {"AetowerBridge", "Sparkle"},
    "AetowerApp": {"AetowerBridge", "AetowerUI"},
    "AetowerUITests": {"AetowerUI"},
}
TARGET = re.compile(r'\.(?:target|executableTarget|testTarget|systemLibrary)\s*\(\s*name:\s*"(\w+)"')
IMPORT = re.compile(r"(?m)^[ \t]*(?:@\w+\s+|(?:public|internal|private|package)\s+)*import\s+"
                    r"(?:(?:struct|class|enum|func|protocol|var|let|typealias)\s+)?(\w+)")


def graph(source):
    # This is deliberately limited to the literal form used by Package.swift.
    # Require review if a target switches to computed dependencies.
    source = re.sub(r"(?m)^\s*//.*$", "", source)
    targets = list(TARGET.finditer(source))
    edges = {}
    for i, match in enumerate(targets):
        name = match[1]
        end = targets[i + 1].start() if i + 1 < len(targets) else len(source)
        declaration = source[match.end():end]
        body = re.search(r"\bdependencies\s*:\s*\[([^]]*)\]", declaration, re.S)
        if not body and re.search(r"\bdependencies\s*:", declaration):
            raise ValueError(f"{name}: expected literal dependencies")
        dependencies = body[1] if body else ""
        dependencies = re.sub(r'\.product\(\s*name:\s*"(\w+)"[^)]*\)', r'"\1"', dependencies)
        if re.sub(r'"\w+"|[\s,]', "", dependencies):
            raise ValueError(f"{name}: unsupported dependency syntax")
        edges[name] = set(re.findall(r'"(\w+)"', dependencies))
    return edges


def validate(edges):
    TopologicalSorter(edges).prepare()
    if edges.keys() != ALLOWED.keys():
        raise ValueError(f"review SwiftPM target changes: {edges.keys() ^ ALLOWED.keys()}")
    for target, dependencies in edges.items():
        forbidden = dependencies - ALLOWED[target]
        if forbidden:
            raise ValueError(f"{target} must not depend on {sorted(forbidden)}")


def check(root):
    edges = graph((root / "Package.swift").read_text())
    validate(edges)
    for target in ("AetowerUI", "AetowerBridge", "AetowerApp"):
        for path in (root / "Sources" / target).rglob("*.swift"):
            for match in IMPORT.finditer(path.read_text()):
                module = match[1]
                if module in ALLOWED and module not in edges[target]:
                    raise ValueError(f"{path}: {target} cannot directly import {module}")


if __name__ == "__main__":
    check(Path(__file__).resolve().parents[1] / "macos")
