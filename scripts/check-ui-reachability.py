"""Fail before builds on unused private UI declarations and static site artifacts."""
from collections import Counter
from html.parser import HTMLParser
from pathlib import Path
import re
import runpy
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


class Markup(HTMLParser):
    """Track unique element paths, retaining parent relationships."""

    def __init__(self):
        super().__init__()
        self.stack = []
        self.paths = set()
        self.inline = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if attrs.get("style"):
            self.inline.append(attrs["style"])
        classes = frozenset((attrs.get("class") or "").split())
        node = (tag, classes)
        self.paths.add((*self.stack, node))
        if tag not in {"area", "base", "br", "col", "embed", "hr", "img", "input",
                       "link", "meta", "param", "source", "track", "wbr"}:
            self.stack.append(node)

    def handle_endtag(self, tag):
        for i in reversed(range(len(self.stack))):
            if self.stack[i][0] == tag:
                del self.stack[i:]
                return


def matches(parts, path):
    """Match tag and class selectors right-to-left, with descendant or child steps."""
    if not path:
        return False
    tag, classes = path[-1]
    target, *required = parts[-1].split(".")
    if (target and target != tag) or not classes.issuperset(required):
        return False
    if len(parts) == 1:
        return True
    if parts[-2] == ">":
        return matches(parts[:-2], path[:-1])
    return any(matches(parts[:-1], path[:i]) for i in range(1, len(path)))


def stylesheet_issues(source, documents):
    # Each document has its own element tree. A shared stylesheet only needs
    # one real match across the pages that load it.
    paths = set()
    inline = []
    for document in documents:
        markup = Markup()
        markup.feed(document)
        markup.close()
        paths.update(markup.paths)
        inline.extend(markup.inline)

    text = source.read_text()
    styles = {}
    for block in re.finditer(r"<style>(.*?)</style>", text, re.S):
        # Preserve offsets for source diagnostics, including multiline comments.
        styles[block.start(1)] = re.sub(r"/\*.*?\*/", lambda m: " " * len(m[0]), block[1], flags=re.S)
    used = set(re.findall(r"var\(\s*(--[\w-]+)", "\n".join([*styles.values(), *inline])))
    for start, css in styles.items():
        def line(offset):
            return text.count("\n", 0, start + offset) + 1

        for match in re.finditer(r"(--[\w-]+)\s*:", css):
            if match[1] not in used:
                yield f"{source}:{line(match.start())}: unused custom property {match[1]}"
        for rule in re.finditer(r"([^{}]+)\{", css):
            if rule[1].lstrip().startswith("@") or "(" in rule[1] or "[" in rule[1]:
                continue
            for item in re.finditer(r"[^,\s][^,]*", rule[1]):
                selector = item[0].strip()
                # Only check class targets with simple ancestry. Leave complex
                # pseudo-classes, attributes and sibling relationships to browsers.
                plain = re.sub(r":(?:hover|focus)\b|::(?:before|after)\b", "", selector)
                parts = plain.replace(">", " > ").split()
                if "." not in plain or not re.fullmatch(r"[\w.>\s-]+", plain):
                    continue
                if not any(matches(parts, path) for path in paths):
                    number = line(rule.start() + item.start())
                    yield f"{source}:{number}: unused selector {selector}"


def site_issues(root):
    site = root / "site"
    home = site / "index.html"
    landing = home.read_text()
    yield from stylesheet_issues(home, [landing])
    generator = runpy.run_path(str(root / "scripts/build-site-pages.py"))
    pages = [page for _, page in generator["iter_pages"]()]
    yield from stylesheet_issues(site / "templates/shell.html", pages)
    markup = "\n".join([landing, *pages])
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
