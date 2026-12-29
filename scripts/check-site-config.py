"""Reject build-time configuration references in public browser code."""
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

CONFIG = re.compile(
    r"\b(?:process|import\s*\.\s*meta)\s*"
    r"""(?:\??\.\s*env\b|(?:\?\.\s*)?\[\s*['"]env['"]\s*\])"""
    r"|\b(?:AETOWER_PRIVATE_|SERVER_ONLY_|PRIVATE_ENV_)\w+"
    r"|\b(?:VITE|NEXT_PUBLIC)_(?:[A-Z0-9_]+_)?"
    r"(?:PRIVATE|SECRET|PASSWORD|TOKEN|API_KEY)(?:_|\b)"
)
TEXT_FILES = {".js", ".cjs", ".mjs", ".html", ".htm", ".json", ".css", ".map", ".webmanifest",
              ".svg", ".xml", ".txt"}


class PublicMarkup(HTMLParser):
    def __init__(self):
        super().__init__()
        self.example_depth = 0
        self.active = False
        self.values = []

    def handle_starttag(self, tag, attrs):
        if tag in {"code", "pre"}:
            self.example_depth += 1
        if tag in {"script", "style"}:
            self.active = True
        # HTMLParser decodes character references in attributes. Even a code
        # example can carry a live event handler or a public metadata value.
        self.values.extend(value for _, value in attrs if value)

    def handle_data(self, data):
        if self.active or not self.example_depth:
            self.values.append(data)

    def handle_comment(self, data):
        self.values.append(data)

    def handle_endtag(self, tag):
        if tag in {"code", "pre"} and self.example_depth:
            self.example_depth -= 1
        if tag in {"script", "style"}:
            self.active = False


def check(root):
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        name = path.name.lower()
        if name in {".env", ".dev.vars"} or name.startswith((".env.", ".dev.vars.")):
            raise SystemExit(f"{path}: unexpected environment file in site output")
        if path.suffix.lower() not in TEXT_FILES and name not in {"_headers", "_redirects"}:
            continue
        content = path.read_text()
        if path.suffix.lower() in {".html", ".htm"}:
            markup = PublicMarkup()
            markup.feed(content)
            markup.close()
            content = "\n".join(markup.values)
        if CONFIG.search(content):
            raise SystemExit(f"{path}: unexpected environment reference in client code")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
