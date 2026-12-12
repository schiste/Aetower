"""Reject build-time configuration references in public browser code."""
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

CONFIG = re.compile(
    r"\b(?:process\s*\.\s*env|import\s*\.\s*meta\s*\.\s*env)\b"
    r"|\b(?:AETOWER_PRIVATE_|SERVER_ONLY_|PRIVATE_ENV_)\w+"
)


class Scripts(HTMLParser):
    def __init__(self):
        super().__init__()
        self.in_script = False
        self.code = []

    def handle_starttag(self, tag, attrs):
        self.in_script = tag == "script"
        for key, value in attrs:
            if value and (key.startswith("on") or self.in_script):
                self.code.append(value)

    def handle_data(self, data):
        if self.in_script:
            self.code.append(data)

    def handle_endtag(self, tag):
        if tag == "script":
            self.in_script = False


def check(root):
    for path in root.rglob("*"):
        if path.suffix not in {".js", ".mjs", ".html", ".json"} or not path.is_file():
            continue
        content = path.read_text()
        if not CONFIG.search(content):
            continue
        if path.suffix == ".html":
            scripts = Scripts()
            scripts.feed(content)
            content = "\n".join(scripts.code)
        if CONFIG.search(content):
            raise SystemExit(f"{path}: unexpected environment reference in client code")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
