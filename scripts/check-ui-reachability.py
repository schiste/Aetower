"""Fail before builds on unused private UI declarations and static site artifacts."""
from collections import Counter
from pathlib import Path
import re
import sys
import string

ROOT = Path(__file__).resolve().parents[1]
PRIVATE = re.compile(
    r"^[ \t]*(?:@State |@ObservationIgnored )?(?:file)?private (?:static )?"
    r"(?:struct|enum|func|var|class|let) (\w+)", re.M
)


PUNCTUATION = string.punctuation.replace("_", "").encode()
SEPARATORS = bytes.maketrans(PUNCTUATION, b" " * len(PUNCTUATION))


def ui_issues(path):
    # Swift private declarations can also be used from same-file extensions.
    text = path.read_text()
    names = Counter(text.encode().translate(SEPARATORS).split())
    matches = list(PRIVATE.finditer(text))
    declarations = Counter(m[1] for m in matches)
    for match in matches:
        name = match[1]
        if name != "CodingKeys" and names[name.encode()] == declarations[name]:
            line = text.count("\n", 0, match.start()) + 1
            yield f"{path}:{line}: unreferenced private declaration {name}"


def site_issues(root):
    site = root / "site"
    template = (site / "templates/shell.html").read_text()
    documents = [p.read_text() for p in site.rglob("*.html")]
    documents.append((root / "scripts/build-site-pages.py").read_text())
    markup = "\n".join(documents)
    classes = set(" ".join(re.findall(r'class="([^"]+)"', markup)).split())
    for style in re.findall(r"<style>(.*?)</style>", template, re.S):
        for name in sorted(set(re.findall(r"\.([a-zA-Z][\w-]*)", style)) - classes):
            yield f"site/templates/shell.html: unused class .{name}"
    for path in sorted((site / "assets").iterdir()):
        if path.is_file() and path.name not in markup:
            yield f"{path}: unreferenced site asset"


if __name__ == "__main__":
    errors = list(site_issues(ROOT))
    for path in sorted((ROOT / "macos/Sources/AetowerUI").rglob("*.swift")):
        errors.extend(ui_issues(path))
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(bool(errors))
