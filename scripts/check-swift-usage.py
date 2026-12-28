"""Catch unreferenced Swift app helpers and write-only view state before builds."""
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
# Preserve interpolation expressions and quoted URLs. Lexical matching can
# miss homonyms and cannot resolve overloads or aliases.
TRIVIA = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:[^"\\\n]|\\.)*"')
PRIVATE = re.compile(
    r"^[ \t]*(?:@State |@ObservationIgnored )?(?:file)?private (?:static )?"
    r"(?:func|var|let) (\w+)", re.M
)
GETTER = re.compile(r"^    (?:static )?var (\w+): [^={\n]+\{", re.M)
# Check plain private row models and SwiftUI props, excluding types whose
# fields may be consumed implicitly by e.g. Codable or Hashable synthesis.
FIELDS_OWNER = re.compile(r"^private struct \w+(?:: View)? \{\n(.*?)^\}", re.M | re.S)
STATUS = re.compile(r"^struct StorageEstimateStatus\b[^\n]*\{\n(.*?)^\}", re.M | re.S)
FIELD = re.compile(r"^    let (\w+):", re.M)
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
    direct_status_reads = set()
    declarations = []
    for path, source in sources.items():
        code = TRIVIA.sub(strip_trivia, source)
        local = {
            name for kind, name, suffix in TOKEN.findall(code)
            if not suffix and (not kind or kind == "let ")
        }
        reads.update(local)
        # Journal and storage estimate fields share names. Match direct
        # accesses to the projection to keep those consumers distinct.
        direct_status_reads.update(re.findall(r"\bstorageEstimateStatus\s*\.\s*(\w+)", code))
        if "Tests" in path.parts:
            continue

        def check(match, consumers, base=0):
            declarations.append((path, code, base + match.start(), match[1], consumers))

        for match in PRIVATE.finditer(code):
            check(match, local)
        for match in GETTER.finditer(code):
            if match[1] != "body":
                check(match, reads)
        for pattern, consumers in ((FIELDS_OWNER, local), (STATUS, direct_status_reads)):
            for owner in pattern.finditer(code):
                for match in FIELD.finditer(owner[1]):
                    check(match, consumers, owner.start(1))

    for path, code, start, name, consumers in declarations:
        if name not in consumers:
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
