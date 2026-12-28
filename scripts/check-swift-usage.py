"""Catch unreferenced internal Swift getters before builds."""
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
# Preserve interpolation expressions and quoted URLs. Lexical matching can
# miss homonyms and cannot resolve overloads or aliases.
TRIVIA = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:[^"\\\n]|\\.)*"')
GETTER = re.compile(r"^    (?:static )?var (\w+): [^={\n]+\{", re.M)
# Skip declarations, argument labels and simple writes. A projected binding
# ($value), comparison, key path, or inout operation is a use.
TOKEN = re.compile(r"\b(func |var |let )?([A-Za-z_]\w*)([ \t]*=(?!=)|:)?")


def strip_trivia(match):
    text = match[0]
    if text.startswith('"') and '\\(' in text:
        return text
    return '\n' * text.count('\n') or ' '


def issues(sources):
    reads = set()
    declarations = []
    for path, source in sources.items():
        code = TRIVIA.sub(strip_trivia, source)
        local = {
            name for kind, name, suffix in TOKEN.findall(code)
            if not suffix and (not kind or kind == "let ")
        }
        reads.update(local)
        if "Tests" in path.parts:
            continue

        for match in GETTER.finditer(code):
            if match[1] != "body":
                declarations.append((path, code, match.start(), match[1]))

    for path, code, start, name in declarations:
        if name not in reads:
            line = code.count("\n", 0, start) + 1
            yield f"{path}:{line}: no Swift read of {name}"


if __name__ == "__main__":
    sources = {
        path.relative_to(ROOT): path.read_text()
        for folder in ("Sources/AetowerApp", "Sources/AetowerUI", "Tests")
        for path in sorted((ROOT / "macos" / folder).rglob("*.swift"))
    }
    errors = list(issues(sources))
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(bool(errors))
